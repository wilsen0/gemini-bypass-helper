#!/bin/sh
# Stop and remove gemini-bypass-helper (does not remove the MCP entry inside Gemini).
set -eu
INSTALL_DIR="$HOME/.local/share/gemini-bypass-helper"
BIN_DIR="$HOME/.local/bin"
AGENT_LABEL="${AGENT_LABEL:-com.wilsen.gemini-bypass-helper-daemon}"
AGENT_PLIST="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null || true
kill $(pgrep -x gemini-bypass-helper-daemon) 2>/dev/null || true
rm -f "$AGENT_PLIST" "$BIN_DIR/gemini-bypass-helper" "$BIN_DIR/gemini-bypass-helper-daemon" "$BIN_DIR/gemini-ctl"
rm -rf "$INSTALL_DIR" /tmp/gemini-bypass-helper-ipc
# Legacy standalone gemini-autoclick installation, if still present.
launchctl bootout "gui/$(id -u)/com.wilsen.gemini-autoclick" 2>/dev/null || true
kill $(pgrep -x gemini-autoclick) 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.wilsen.gemini-autoclick.plist" "$BIN_DIR/gemini-autoclick"
rm -rf "$HOME/.local/share/gemini-autoclick"
echo "gemini-bypass-helper uninstalled (remove the Local Shell entry in Gemini's Connected apps UI if still present)"
