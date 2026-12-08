#!/bin/bash
# 刘海岛: core logic, hook-config edits, and the real bridge against the real socket.
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
mkdir -p build/module-cache
COMMON=(-swift-version 5 -target arm64-apple-macos26.0 -sdk "$(xcrun --show-sdk-path)" \
  -module-cache-path "$PROJECT_DIR/build/module-cache" -parse-as-library)
xcrun swiftc "${COMMON[@]}" -O -module-name DewDeskBridge Sources/Bridge/DewDeskBridge.swift -o build/dewdesk-bridge
xcrun swiftc "${COMMON[@]}" Sources/App/IslandCore.swift Sources/App/IslandServer.swift Tests/IslandTests.swift -o build/IslandTests
build/IslandTests --bridge "$PROJECT_DIR/build/dewdesk-bridge"
# The panel on screen: the approval card's button takes a click.
xcrun swiftc "${COMMON[@]}" -framework AppKit Sources/App/IslandCore.swift Sources/App/IslandPanel.swift \
  Tests/IslandPanelTests.swift -o build/IslandPanelTests
build/IslandPanelTests
