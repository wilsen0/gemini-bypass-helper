#!/bin/sh
# Stop and remove gemini-task-shell (does not remove the MCP entry inside Gemini).
set -eu
INSTALL_DIR="$HOME/.local/share/gemini-task-shell"
BIN_DIR="$HOME/.local/bin"
AGENT_LABEL="${AGENT_LABEL:-com.wilsen.gemini-task-shell-helper}"
AGENT_PLIST="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null || true
kill $(pgrep -x gemini-task-shell-helper) 2>/dev/null || true
rm -f "$AGENT_PLIST" "$BIN_DIR/gemini-task-shell" "$BIN_DIR/gemini-task-shell-helper"
rm -rf "$INSTALL_DIR" /tmp/gemini-task-shell-ipc
echo "gemini-task-shell uninstalled (remove the Local Shell entry in Gemini's Connected apps UI if still present)"
