#!/bin/bash
# Presses the built app's real menus, buttons and panels against fixtures:
# a scratch state folder, a scratch git project and an unreachable machine.
# No window is shown and nothing of the user's is read or written.
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
scripts/build.sh >/dev/null
BIN="$PROJECT_DIR/build/Dewdesk.app/Contents/MacOS/VirtualWorkplace"
FIX="$(mktemp -d)"
trap 'rm -rf "$FIX"' EXIT
FIX="$(cd "$FIX" && pwd -P)"
g() { git -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c protocol.file.allow=always "$@"; }
mkdir -p "$FIX/state" "$FIX/work" "$FIX/remote"
g init -q --bare -b main "$FIX/remote/origin.git"
g clone -q "$FIX/remote/origin.git" "$FIX/seed" 2>/dev/null
echo one > "$FIX/seed/a.txt"
g -C "$FIX/seed" add . && g -C "$FIX/seed" commit -q -m one && g -C "$FIX/seed" push -q -u origin main
g clone -q "$FIX/remote/origin.git" "$FIX/work/app"
echo two > "$FIX/seed/a.txt"
g -C "$FIX/seed" commit -q -am two && g -C "$FIX/seed" push -q
printf '{"roots": ["%s"]}\n' "$FIX/work" > "$FIX/state/projects.json"
printf '[{"name": "自检机器", "ssh": "dewdesk-check.invalid"}]\n' > "$FIX/state/machines.json"
# Bounded: a press that never reaches its button must fail, not hang.
perl -e 'alarm 300; exec @ARGV' "$BIN" --check-interaction "$FIX/state"
[ "$(git -C "$FIX/work/app" rev-parse HEAD)" = "$(git -C "$FIX/seed" rev-parse HEAD)" ] \
  || { echo "FAIL: the fixture checkout was not fast-forwarded on disk" >&2; exit 1; }
echo "PASS: the fixture checkout on disk matches its remote"
