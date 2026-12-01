#!/bin/bash
# Deploy the Lark → Dewdesk todo watcher as a Claude Code skill and (re)start its
# launchd service. The service must not run from this checkout: background
# processes are denied access to ~/Documents and similar protected folders.
set -euo pipefail
SOURCE="$(cd "$(dirname "$0")" && pwd)"
TARGET="${CLAUDE_SKILLS_DIR:-$HOME/.claude/skills}/lark-todo-board"
for tool in python3 lark-cli claude; do
    command -v "$tool" >/dev/null 2>&1 || { echo "Missing required tool: $tool" >&2; exit 1; }
done
mkdir -p "$TARGET/scripts"
install -m 0644 "$SOURCE/SKILL.md" "$SOURCE/judge-prompt.md" "$TARGET/"
install -m 0755 "$SOURCE/scripts/lark_todo_board.py" "$TARGET/scripts/"
echo "Installed skill files to $TARGET"
if [ "${1:-}" = "--no-service" ]; then
    echo "Skipped the launchd service (--no-service)."
    exit 0
fi
python3 "$TARGET/scripts/lark_todo_board.py" service install
echo "Check it with: python3 $TARGET/scripts/lark_todo_board.py service status"
