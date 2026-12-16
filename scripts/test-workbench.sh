#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
mkdir -p build/module-cache
xcrun swiftc -swift-version 5 -target arm64-apple-macos26.0 -parse-as-library \
  -module-cache-path "$PROJECT_DIR/build/module-cache" -framework AppKit \
  Sources/App/LocalCommand.swift Sources/App/ProjectSync.swift Sources/App/DevMachines.swift Sources/App/WorkbenchPanels.swift \
  Tests/WorkbenchTests.swift -o build/WorkbenchTests
build/WorkbenchTests
