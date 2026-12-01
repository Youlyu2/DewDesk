#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_SOURCE="$PROJECT_DIR/build/Dewdesk.app"
SAVER_SOURCE="$PROJECT_DIR/build/VirtualWorkplace.saver"
if [ ! -d "$APP_SOURCE" ] || [ ! -d "$SAVER_SOURCE" ]; then
    echo "Run ./scripts/build.sh first." >&2
    exit 1
fi
BACKUP_DIR="$HOME/Library/Application Support/VirtualWorkplace/Backups/$(date +%Y%m%d-%H%M%S)-$$"
install_own_bundle() {
    local source="$1" destination="$2" expected_id="$3"
    if [ -e "$destination" ]; then
        local actual_id
        actual_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$destination/Contents/Info.plist" 2>/dev/null || true)"
        if [ "$actual_id" != "$expected_id" ]; then
            echo "Refusing to replace a different application: $destination ($actual_id)" >&2
            exit 1
        fi
        mkdir -p "$BACKUP_DIR"
        ditto "$destination" "$BACKUP_DIR/$(basename "$destination")"
        rm -rf "$destination"
    fi
    mkdir -p "$(dirname "$destination")"
    ditto "$source" "$destination"
    codesign --verify --strict "$destination"
    echo "Installed $destination"
}
install_own_bundle "$APP_SOURCE" "$HOME/Applications/Dewdesk.app" com.virtualworkplace.prototype
# The app used to be installed as 虚拟工位.app. Retire that copy (backed up, same
# bundle ID only) so Launch Services has one app for this identifier.
LEGACY_APP="$HOME/Applications/虚拟工位.app"
if [ -e "$LEGACY_APP" ]; then
    legacy_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$LEGACY_APP/Contents/Info.plist" 2>/dev/null || true)"
    if [ "$legacy_id" = com.virtualworkplace.prototype ]; then
        mkdir -p "$BACKUP_DIR"
        ditto "$LEGACY_APP" "$BACKUP_DIR/$(basename "$LEGACY_APP")"
        rm -rf "$LEGACY_APP"
        echo "Retired legacy $LEGACY_APP (backed up)"
    fi
fi
install_own_bundle "$SAVER_SOURCE" "$HOME/Library/Screen Savers/VirtualWorkplace.saver" com.virtualworkplace.screensaver
# Each install keeps a full copy of what it replaced. Keep the three newest of
# this script's own "YYYYMMDD-HHMMSS-PID" folders; anything else there is left alone.
BACKUP_ROOT="$HOME/Library/Application Support/VirtualWorkplace/Backups"
if [ -d "$BACKUP_ROOT" ]; then
    ls -1 "$BACKUP_ROOT" | grep -E '^[0-9]{8}-[0-9]{6}-[0-9]+$' | sort -r | tail -n +4 | while IFS= read -r old; do
        rm -rf "${BACKUP_ROOT:?}/$old"
    done
fi
echo "Select VirtualWorkplace (Dewdesk) in System Settings > Wallpaper > Screen Saver."
echo "Existing bundles were backed up to $BACKUP_DIR if replacements were needed."
echo "System screen saver selection, password policy, and sleep settings were not changed."
