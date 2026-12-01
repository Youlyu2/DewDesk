#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
# The runner: guard decisions, usage maths, and scheduled rounds against a fake claude.
python3 integrations/autopilot/test_autopilot.py
# The runner must also start under the system Python the app launches it with.
/usr/bin/python3 integrations/autopilot/dewdesk_autopilot.py --help >/dev/null
mkdir -p build/module-cache
xcrun swiftc -swift-version 5 -target arm64-apple-macos26.0 -parse-as-library \
  -module-cache-path "$PROJECT_DIR/build/module-cache" -framework AppKit \
  Sources/App/LocalCommand.swift Sources/App/Autopilot.swift \
  Tests/AutopilotTests.swift -o build/AutopilotTests
build/AutopilotTests
