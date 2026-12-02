#!/bin/bash
# Docks the running app's side panel at the right edge and photographs the
# right side of the main display twice: right after docking, and after the
# panel has had time to tuck itself away (keep the mouse off it meanwhile).
# Needs Screen Recording permission for the terminal that runs it.
set -euo pipefail
OUT="${1:-$(cd "$(dirname "$0")/.." && pwd)/build/side-panel}"
STATE="${WORKPLACE_STATE_PATH:-$HOME/Library/Application Support/VirtualWorkplace/state.json}"
WIDTH=$(osascript -l JavaScript -e 'ObjC.import("AppKit"); Math.round($.NSScreen.mainScreen.frame.size.width)')
osascript -l JavaScript -e 'function run(argv) { ObjC.import("Foundation");
  $.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately(
    "local.virtualworkplace.dockSidePanel", argv[0], $(), true) }' "$STATE"
perl -e 'select(undef,undef,undef,0.3)'
screencapture -x -R "$((WIDTH - 360)),0,360,900" "$OUT-docked.png"
perl -e 'select(undef,undef,undef,2.5)'
screencapture -x -R "$((WIDTH - 360)),0,360,900" "$OUT-tucked.png"
echo "$OUT-docked.png $OUT-tucked.png"
