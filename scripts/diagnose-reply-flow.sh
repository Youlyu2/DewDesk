#!/bin/bash
# End-to-end check of the reply list in a real, isolated app instance:
# fixture Claude folders, its own state file, no window (menu bar only).
# It proves that a conversation which newly starts waiting reaches the shared
# snapshot and makes the character wave. Nothing of the user's is read or written.
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$PROJECT_DIR/build/Dewdesk.app/Contents/MacOS/VirtualWorkplace"
[ -x "$BIN" ] || { echo "Build first: scripts/build.sh" >&2; exit 1; }
FIX="$(mktemp -d)"
PID=""
cleanup() { if [ -n "$PID" ]; then kill "$PID" 2>/dev/null || true; wait "$PID" 2>/dev/null || true; fi; rm -rf "$FIX"; }
trap cleanup EXIT
mkdir -p "$FIX/claude/sessions" "$FIX/desktop/account/org" "$FIX/state"

session() { # id, last assistant uuid, seconds since the turn ended, category, question
python3 - "$FIX/desktop/account/org/$1.json" "$@" <<'PY'
import json, sys, time
path, sid, last, ago, category, ask = sys.argv[1:7]
now = time.time() * 1000
row = {"sessionId": sid, "title": "夹具会话 " + sid[-1], "isArchived": False, "lastAssistantUuid": last,
       "lastTurnEdgeAt": now - float(ago) * 1000, "lastActivityAt": now - float(ago) * 1000, "lastFocusedAt": now - 10,
       "cwd": "/nonexistent", "postTurnSummary": {"status_category": category, "status_detail": "夹具", "needs_action": ask,
                                                    "summarizes_uuid": last}}
if ask: row["answerBox"] = {"afterUuid": last, "ask": ask, "blocked": category == "blocked"}
tmp = path + ".tmp"
json.dump(row, open(tmp, "w"), ensure_ascii=False)
import os; os.replace(tmp, path)
PY
}
state() { # prints: reply-count action-kind
python3 - "$FIX/state/state.json" <<'PY'
import json, sys
try: s = json.load(open(sys.argv[1]))
except Exception: print("- -"); raise SystemExit
q = s.get("replyQueue")
print("none" if q is None else sum(1 for i in q if i["kind"] != "finished"), (s.get("action") or {}).get("kind", "-"))
PY
}
wait_for() { # description, expected "count action" pattern (grep -E), seconds
  for _ in $(seq 1 $(( $3 * 4 ))); do
    if state | grep -Eq "$2"; then echo "ok   $1 ($(state))"; return 0; fi
    perl -e 'select(undef,undef,undef,0.25)'
  done
  echo "FAIL $1: state is '$(state)'" >&2; exit 1
}

# A Claude-sourced, empty starting state, so the instance watches replies from the first second.
python3 - "$FIX/state/state.json" <<'PY'
import json, sys, time
apple = time.time() - 978307200
json.dump({"schemaVersion": 1, "mode": "automatic", "preferredPosture": "sitting", "tasks": [], "updatedAt": apple,
           "isOnline": False, "demoRunning": False, "taskOrigin": "claude"}, open(sys.argv[1], "w"))
PY
session local_fixture-a a-1 7200 blocked "旧问题：要提交吗？"
session local_fixture-b b-1 30 completed ""

CLAUDE_CONFIG_DIR="$FIX/claude" DEWDESK_CLAUDE_DESKTOP_SESSIONS="$FIX/desktop" \
  "$BIN" --state-path "$FIX/state/state.json" --hidden >"$FIX/app.log" 2>&1 &
PID=$!
wait_for "the conversation already waiting at launch is listed, without a wave" '^1 -$' 20
perl -e 'select(undef,undef,undef,4)'
state | grep -Eq '^1 -$' || { echo "FAIL waved at something that was already waiting: $(state)" >&2; exit 1; }
echo "ok   still no wave after the list settled"

session local_fixture-b b-2 1 blocked "新问题：先做哪个？"
wait_for "a conversation that newly needs an answer is listed and the character waves" '^2 wave$' 15

session local_fixture-b b-3 1 completed ""
wait_for "answering it takes it off the list again" '^1 ' 15
kill -0 "$PID" 2>/dev/null || { echo "FAIL the app exited early" >&2; cat "$FIX/app.log" >&2; exit 1; }
echo "PASS: reply list and wave verified end to end in an isolated instance"
