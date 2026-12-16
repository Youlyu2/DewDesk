#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
mkdir -p build/module-cache
xcrun swiftc -swift-version 5 -target arm64-apple-macos26.0 -parse-as-library \
  -module-cache-path "$PROJECT_DIR/build/module-cache" -framework AppKit -framework QuartzCore -framework CoreGraphics -lsqlite3 \
  Sources/Shared/*.swift Sources/App/LocalCommand.swift Sources/App/ProjectSync.swift Sources/App/DevMachines.swift \
  Sources/App/WorkbenchPanels.swift Sources/App/SidePanel.swift Tests/SidePanelTests.swift -o build/SidePanelTests
build/SidePanelTests
