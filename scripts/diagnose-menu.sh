#!/bin/bash
# Photographs the running app's menu bar menu: asks Dewdesk to drop its menu
# open for two seconds and captures the top-right corner of the main display.
# Needs Screen Recording permission for the terminal that runs it.
set -euo pipefail
OUT="${1:-$(cd "$(dirname "$0")/.." && pwd)/build/menu-peek.png}"
STATE="${WORKPLACE_STATE_PATH:-$HOME/Library/Application Support/VirtualWorkplace/state.json}"
WIDTH=$(osascript -l JavaScript -e 'ObjC.import("AppKit"); Math.round($.NSScreen.mainScreen.frame.size.width)')
osascript -l JavaScript -e 'function run(argv) { ObjC.import("Foundation");
  $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately(
    "local.virtualworkplace.peekMenu", argv[0], $(), true) }' "$STATE"
perl -e 'select(undef,undef,undef,1.2)'
mkdir -p "$(dirname "$OUT")"
screencapture -x -R "$((WIDTH - 820)),0,820,760" "$OUT"
echo "$OUT"
