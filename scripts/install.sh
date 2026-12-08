#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_SOURCE="$PROJECT_DIR/build/DewDesk.app"
SAVER_SOURCE="$PROJECT_DIR/build/DewDesk.saver"
if [ ! -d "$APP_SOURCE" ] || [ ! -d "$SAVER_SOURCE" ]; then
    echo "Run ./scripts/build.sh first." >&2
    exit 1
fi
SUPPORT="$HOME/Library/Application Support"
# Before the rename to DewDesk the data lived in …/VirtualWorkplace. Move it
# and leave a link at the old path (the app does the same on launch; doing it
# here first keeps this script's backups from creating a second folder).
if [ -d "$SUPPORT/VirtualWorkplace" ] && [ ! -L "$SUPPORT/VirtualWorkplace" ] && [ ! -e "$SUPPORT/DewDesk" ]; then
    mv "$SUPPORT/VirtualWorkplace" "$SUPPORT/DewDesk"
    ln -s "$SUPPORT/DewDesk" "$SUPPORT/VirtualWorkplace"
    echo "Moved the data folder to $SUPPORT/DewDesk (link left at the old path)"
fi
BACKUP_DIR="$SUPPORT/DewDesk/Backups/$(date +%Y%m%d-%H%M%S)-$$"
APP_IDS="com.dewdesk.app com.virtualworkplace.prototype"
SAVER_IDS="com.dewdesk.screensaver com.virtualworkplace.screensaver"

bundle_id() { /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null || true; }
is_ours() { local id="$1" allowed="$2"; [ -n "$id" ] && [[ " $allowed " == *" $id "* ]]; }

install_own_bundle() {
    local source="$1" destination="$2" allowed="$3"
    if [ -e "$destination" ]; then
        local actual_id
        actual_id="$(bundle_id "$destination")"
        if ! is_ours "$actual_id" "$allowed"; then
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

# Earlier names of the same app or saver: back up and remove, ours only, so
# System Settings and Launch Services see one copy.
retire() {
    local legacy="$1" allowed="$2"
    [ -e "$legacy" ] || return 0
    # On a case-insensitive disk Dewdesk.app and DewDesk.app are the same folder.
    [ "$legacy" -ef "$3" ] && return 0
    if is_ours "$(bundle_id "$legacy")" "$allowed"; then
        mkdir -p "$BACKUP_DIR"
        ditto "$legacy" "$BACKUP_DIR/$(basename "$legacy")"
        rm -rf "$legacy"
        echo "Retired $legacy (backed up)"
    fi
}

APP_DEST="$HOME/Applications/DewDesk.app"
SAVER_DEST="$HOME/Library/Screen Savers/DewDesk.saver"
install_own_bundle "$APP_SOURCE" "$APP_DEST" "$APP_IDS"
retire "$HOME/Applications/Dewdesk.app" "$APP_IDS" "$APP_DEST"
retire "$HOME/Applications/虚拟工位.app" "$APP_IDS" "$APP_DEST"
install_own_bundle "$SAVER_SOURCE" "$SAVER_DEST" "$SAVER_IDS"
retire "$HOME/Library/Screen Savers/VirtualWorkplace.saver" "$SAVER_IDS" "$SAVER_DEST"

# Each install keeps a full copy of what it replaced. Keep the three newest of
# this script's own "YYYYMMDD-HHMMSS-PID" folders; anything else there is left alone.
BACKUP_ROOT="$SUPPORT/DewDesk/Backups"
if [ -d "$BACKUP_ROOT" ]; then
    ls -1 "$BACKUP_ROOT" | grep -E '^[0-9]{8}-[0-9]{6}-[0-9]+$' | sort -r | tail -n +4 | while IFS= read -r old; do
        rm -rf "${BACKUP_ROOT:?}/$old"
    done
fi
echo "Select DewDesk in System Settings > Wallpaper > Screen Saver."
echo "Existing bundles were backed up to $BACKUP_DIR if replacements were needed."
echo "System screen saver selection, password policy, and sleep settings were not changed."
