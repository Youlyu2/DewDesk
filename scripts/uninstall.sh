#!/bin/bash
set -euo pipefail
APP_IDS="com.dewdesk.app com.virtualworkplace.prototype"
SAVER_IDS="com.dewdesk.screensaver com.virtualworkplace.screensaver"
remove_own_bundle() {
    local destination="$1" allowed="$2"
    [ -e "$destination" ] || return 0
    local actual_id
    actual_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$destination/Contents/Info.plist" 2>/dev/null || true)"
    if [ -z "$actual_id" ] || [[ " $allowed " != *" $actual_id "* ]]; then
        echo "Refusing to remove a different application: $destination ($actual_id)" >&2
        return 1
    fi
    rm -rf "$destination"
    echo "Removed $destination"
}
remove_own_bundle "$HOME/Applications/DewDesk.app" "$APP_IDS"
# Install names before the rename to DewDesk.
remove_own_bundle "$HOME/Applications/虚拟工位.app" "$APP_IDS"
remove_own_bundle "$HOME/Library/Screen Savers/DewDesk.saver" "$SAVER_IDS"
remove_own_bundle "$HOME/Library/Screen Savers/VirtualWorkplace.saver" "$SAVER_IDS"
echo "Preserved DewDesk state and backups in ~/Library/Application Support/DewDesk."
echo "Choose another screen saver in System Settings if this one was selected."
