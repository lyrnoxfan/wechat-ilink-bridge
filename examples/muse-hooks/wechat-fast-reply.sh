#!/usr/bin/env bash
# Fast WeChat auto-reply poller (2026-12-24 speed-up, user wants near
# instant): poll attempts every 5s, and inside one run the long-poll
# fetch loops back-to-back with no gap for ~45s, so message detection
# is near-continuous. Long-poll returns the instant a message arrives;
# the only uncovered gap is <=5s between runs. Wakes the AI worker
# only when there's something to reply to; silent runs cost no tokens.
set -euo pipefail
source "$HATCH_HOOK_RUNTIME"

BRIDGE_DIR="${WX_BRIDGE_DIR:-$HOME/workspace/wechat-ilink-bridge}"
STATE_DIR="${WX_STATE_DIR:-$BRIDGE_DIR/state}"
CLI="$BRIDGE_DIR/src/cli/index.js"
POLL_LOCK="$HOME/hooks/state/wechat-fast-reply.poll.lock"

# Only one poll at a time: attempts every 5s mostly skip while a run
# is looping; the first attempt after it ends restarts within <=5s.
exec 9>"$POLL_LOCK"
if ! flock -n 9; then
  silent "previous poll still running; skip"
  exit 0
fi

# Heal stale wxb account locks (no stale detection in wxb itself).
for lockfile in "$STATE_DIR"/accounts/*.lock; do
  [ -f "$lockfile" ] || continue
  lock_pid="$(jq -r '.pid // empty' "$lockfile" 2>/dev/null || true)"
  if [ -z "$lock_pid" ]; then
    log "removing unreadable wxb lock" "{\"file\":\"$lockfile\"}"
    rm -f "$lockfile"
  elif ! ps -p "$lock_pid" -o cmd= 2>/dev/null | grep -q "index.js"; then
    log "removing stale wxb lock" "{\"pid\":\"$lock_pid\",\"file\":\"$lockfile\"}"
    rm -f "$lockfile"
  fi
done

# Loop long-polls back-to-back: fetch --timeout 15000 waits up to 15s
# and returns instantly on a message; empty result immediately starts
# the next fetch, no idle gap. Start a new fetch only while elapsed
# < 40s; each fetch is SIGKILLed at 20s, so worst case ends by ~60s,
# inside the 60s script timeout. --download-media so the worker can
# actually see images/videos.
start_ts="$(date +%s)"
while [ $(( $(date +%s) - start_ts )) -lt 40 ]; do
  out="$(env WX_STATE_DIR="$STATE_DIR" timeout -s KILL 20 node "$CLI" fetch --timeout 15000 --download-media --json 2>/dev/null)" || {
    log "wxb fetch failed; retrying in loop"
    sleep 2
    continue
  }

  if printf '%s' "$out" | jq -e '.ok == false' >/dev/null 2>&1; then
    code="$(printf '%s' "$out" | jq -r '.error.code // empty')"
    log "wxb fetch returned error" "{\"code\":\"$code\"}"
    case "$code" in
      *SESSION*|*EXPIRED*|*LOGIN*|*AUTH*|*NO_ACCOUNT*)
        wake "wechat-session-expired" '{"expired":true}'
        exit 0
        ;;
      *)
        sleep 2
        continue
        ;;
    esac
  fi

  msgs="$(printf '%s' "$out" | jq -c '[.data.messages[]? | select(.direction == "incoming") | {id, fromUserId, type, text, attachments: [.attachments[]? | {kind, path, mimeType}]}]')"
  count="$(printf '%s' "$msgs" | jq 'length')"

  if [ "$count" -eq 0 ]; then
    continue
  fi

  # Debounce bursts (2026-12-24: user sent 3 msgs in 5s, each woke its
  # own worker, 3x4 bubbles interleaved + repeated apologies = chaos).
  # Wait 3s and fetch once more so a burst becomes ONE wake, one reply
  # turn. Extra fetch failure is fine; we already have messages.
  sleep 3
  out2="$(env WX_STATE_DIR="$STATE_DIR" timeout -s KILL 10 node "$CLI" fetch --timeout 1000 --download-media --json 2>/dev/null)" || out2=""
  if [ -n "$out2" ]; then
    msgs2="$(printf '%s' "$out2" | jq -c '[.data.messages[]? | select(.direction == "incoming") | {id, fromUserId, type, text, attachments: [.attachments[]? | {kind, path, mimeType}]}]' 2>/dev/null || echo '[]')"
    msgs="$(jq -cn --argjson a "$msgs" --argjson b "$msgs2" '($a + $b) | unique_by(.id)')"
    count="$(printf '%s' "$msgs" | jq 'length')"
  fi

  # Conversation context: latest 10 messages with the same sender(s)
  # before the new ones, safe fields only (no contextToken / media keys).
  history="[]"
  history_file="$(ls "$STATE_DIR"/accounts/*.messages.jsonl 2>/dev/null | head -n 1)"
  if [ -n "$history_file" ]; then
    history="$(jq -cn --argjson msgs "$msgs" '
      ($msgs | map(.fromUserId) | unique) as $senders
      | ($msgs | map(.id)) as $newIds
      | [inputs
         | select((.fromUserId as $u | $senders | index($u)) or (.toUserId as $u | $senders | index($u)))
         | select(.id as $id | ($newIds | index($id) | not))
         | {id, direction, fromUserId, toUserId, timestamp, type, text, fileName: (.attachment.fileName // null)}]
      | .[-10:]' "$history_file" 2>/dev/null || echo "[]")"
  fi

  log "new incoming wechat messages" "{\"count\":$count}"
  wake "wechat-new-messages" "{\"messages\":$msgs,\"history\":$history}"
  exit 0
done

silent "no new incoming wechat messages"