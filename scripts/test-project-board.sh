#!/bin/bash
set -euo pipefail
PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"
mkdir -p build/module-cache
xcrun swiftc -swift-version 5 -target arm64-apple-macos26.0 -parse-as-library \
  -module-cache-path "$PROJECT_DIR/build/module-cache" -framework AppKit -lsqlite3 \
  Sources/Shared/AgentPuppet.swift Sources/Shared/Model.swift Sources/Shared/PendingWeather.swift Sources/Shared/PendingNote.swift \
  Sources/Shared/PendingNoteStore.swift Sources/Shared/PendingNoteInbox.swift Sources/Shared/StateStore.swift \
  Sources/Shared/CodexRolloutDetails.swift Sources/Shared/CodexRemoteIndex.swift Sources/Shared/CodexStreamDetails.swift \
  Sources/Shared/CodexDesktopObserver.swift Sources/Shared/CodexLiveTaskSource.swift Sources/Shared/CodexRolloutObserver.swift \
  Sources/Shared/ClaudeSessionObserver.swift Sources/Shared/ClaudeReplyQueue.swift Sources/Shared/ClaudeProjects.swift \
  Tests/ProjectBoardTests.swift -o build/ProjectBoardTests
build/ProjectBoardTests
