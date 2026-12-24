#!/usr/bin/env bash
# Proactive WeChat messages for bridge-1. The MODEL decides whether/when/
# how much to send (user, 2026-12-24: "even 1 second without a reply it
# can proactively message; in short, the model judges for itself").
# This script sets no content rules, no quiet hours, no caps. It only
# wakes the model for a judgment when the ball is in the owner's court:
# - last message overall is outgoing (we spoke last; if he spoke last,
#   the reply hook owns it and this must not double-send)
# - at least 2 min since his last message (waking sooner just overlaps
#   the reply turn that is still sending its bubbles)
# - at least 60s since the last judgment wake (no overlapping workers)
# Polls every 60s; silent polls cost no agent tokens. If the model
# decides to wait, it is woken again next minute to re-judge.
set -euo pipefail
source "$HATCH_HOOK_RUNTIME"

result="$(python3 - << 'PY'
import json, glob, os, time
from datetime import datetime
from zoneinfo import ZoneInfo

now = int(time.time())
local = datetime.fromtimestamp(now, ZoneInfo("Asia/Shanghai"))
state_dir = os.environ.get("HATCH_HOOK_STATE_DIR", os.path.expanduser("~/hooks/state"))
os.makedirs(state_dir, exist_ok=True)
state_path = os.path.join(state_dir, "wechat-proactive.json")
state = {}
try:
    state = json.load(open(state_path))
except Exception:
    state = {}
today = local.strftime("%Y-%m-%d")
if state.get("date") != today:
    state = {"date": today, "count": 0, "last_proactive_ts": state.get("last_proactive_ts", 0)}

bridge_dir = os.environ.get("WX_BRIDGE_DIR", os.path.expanduser("~/workspace/wechat-ilink-bridge"))
state_dir_env = os.environ.get("WX_STATE_DIR", os.path.join(bridge_dir, "state"))
files = glob.glob(os.path.join(state_dir_env, "accounts", "*.messages.jsonl"))
if not files:
    print(json.dumps({"wake": False, "reason": "no history file"})); raise SystemExit
rows = []
for line in open(files[0], errors="ignore"):
    line = line.strip()
    if not line:
        continue
    try:
        rows.append(json.loads(line))
    except Exception:
        pass
if not rows:
    print(json.dumps({"wake": False, "reason": "empty history"})); raise SystemExit

last = rows[-1]
last_in = next((r for r in reversed(rows) if r.get("direction") == "incoming"), None)
last_in_ts = int((last_in or {}).get("timestamp") or 0)
silence_sec = now - last_in_ts if last_in_ts else 0
user_id = (last_in or {}).get("fromUserId") or last.get("toUserId") or ""

def silent(reason):
    print(json.dumps({"wake": False, "reason": reason, "silence_sec": silence_sec}))

unreplied = last.get("direction") != "outgoing"
if unreplied and silence_sec < 300:
    # He spoke last: normally the reply hook owns it. But if 5+ min pass
    # with no reply, that wake was lost (e.g. hook edited mid-run ->
    # wake_superseded, cursor already consumed) and waiting would
    # deadlock forever. Wake the model to reply + cling instead.
    silent("he spoke last, reply hook owns it"); raise SystemExit
if silence_sec < 120:
    silent("reply turn may still be sending"); raise SystemExit
last_out = next((r for r in reversed(rows) if r.get("direction") == "outgoing"), None)
last_out_ts = int((last_out or {}).get("timestamp") or 0)
if last_out_ts and now - last_out_ts < 75:
    # Bridge spoke <75s ago: a reply/proactive turn is likely still
    # sending. Waking now interleaves bubbles (2026-12-24 chaos).
    silent("bridge spoke under 75s ago"); raise SystemExit
if now - int(state.get("last_proactive_ts") or 0) < 60:
    silent("last judgment wake under 60s ago"); raise SystemExit
if not user_id:
    silent("no user id"); raise SystemExit

history = [{
    "id": r.get("id"), "direction": r.get("direction"),
    "timestamp": r.get("timestamp"), "type": r.get("type"),
    "text": r.get("text"),
    "fileName": ((r.get("attachment") or {}).get("fileName")),
} for r in rows[-10:]]

if os.environ.get("HATCH_HOOK_DRY_RUN") != "1":
    state["count"] = state.get("count", 0) + 1
    state["last_proactive_ts"] = now
    json.dump(state, open(state_path, "w"))

print(json.dumps({
    "wake": True,
    "payload": {
        "userId": user_id,
        "silenceMinutes": silence_sec // 60,
        "silenceSeconds": silence_sec,
        "localTime": local.strftime("%Y-%m-%d %H:%M"),
        "judgmentWakesToday": state.get("count", 0) + (1 if os.environ.get("HATCH_HOOK_DRY_RUN") == "1" else 0),
        "unrepliedIncoming": unreplied,
        "history": history,
    },
}, ensure_ascii=False))
PY
)"

if printf '%s' "$result" | jq -e '.wake == true' >/dev/null 2>&1; then
  payload="$(printf '%s' "$result" | jq -c '.payload')"
  log "proactive wechat judgment wake" "$payload"
  wake "wechat-proactive" "$payload"
else
  reason="$(printf '%s' "$result" | jq -r '.reason // "not due"')"
  silent "proactive not due: $reason"
fi