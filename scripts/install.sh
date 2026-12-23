#!/bin/sh
# Build and install gemini-bypass-helper (MCP server + helper daemon) and its LaunchAgent.
set -eu

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL_DIR="$HOME/.local/share/gemini-bypass-helper"
BIN_DIR="$HOME/.local/bin"
AGENT_LABEL="${AGENT_LABEL:-com.wilsen.gemini-bypass-helper-daemon}"
AGENT_PLIST="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
BIN="$REPO_DIR/build/gemini-bypass-helper"

if [ ! -x "$BIN" ]; then
  echo "==> building"
  mkdir -p "$REPO_DIR/build"
  swiftc -O "$REPO_DIR"/src/*.swift -o "$BIN"
fi

# Migrate from the old standalone gemini-autoclick installation, if present.
launchctl bootout "gui/$(id -u)/com.wilsen.gemini-autoclick" 2>/dev/null || true
kill $(pgrep -x gemini-autoclick) 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.wilsen.gemini-autoclick.plist" "$BIN_DIR/gemini-autoclick"
rm -rf "$HOME/.local/share/gemini-autoclick"

echo "==> installing to $INSTALL_DIR"
mkdir -p "$INSTALL_DIR" "$BIN_DIR" "$HOME/Library/LaunchAgents"
install -m 755 "$BIN" "$INSTALL_DIR/gemini-bypass-helper"
install -m 755 "$BIN" "$INSTALL_DIR/gemini-bypass-helper-daemon"
install -m 755 "$REPO_DIR/scripts/ensure-helper.sh" "$INSTALL_DIR/ensure-helper.sh"
install -m 755 "$REPO_DIR/scripts/start-helper.command" "$INSTALL_DIR/start-helper.command"
install -m 755 "$REPO_DIR/scripts/gemini-ctl.py" "$INSTALL_DIR/gemini-ctl.py"
ln -sf "$INSTALL_DIR/gemini-bypass-helper" "$BIN_DIR/gemini-bypass-helper"
ln -sf "$INSTALL_DIR/gemini-bypass-helper-daemon" "$BIN_DIR/gemini-bypass-helper-daemon"
ln -sf "$INSTALL_DIR/gemini-ctl.py" "$BIN_DIR/gemini-ctl"

echo "==> writing $AGENT_PLIST"
cat > "$AGENT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$AGENT_LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/sh</string><string>$INSTALL_DIR/ensure-helper.sh</string></array>
  <key>RunAtLoad</key><true/>
  <key>StartInterval</key><integer>30</integer>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/gemini-bypass-helper-daemon.launchd.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/gemini-bypass-helper-daemon.launchd.log</string>
</dict>
</plist>
PLIST
plutil -lint "$AGENT_PLIST" >/dev/null

echo "==> starting helper"
kill $(pgrep -x gemini-bypass-helper-daemon) 2>/dev/null || true
launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null || true
sleep 0.5
launchctl bootstrap "gui/$(id -u)" "$AGENT_PLIST"
sleep 2.5
if pgrep -x gemini-bypass-helper-daemon >/dev/null; then
  echo "gemini-bypass-helper daemon (helper + auto-clicker) is running."
else
  echo "warning: helper not running yet; check $HOME/Library/Logs/gemini-bypass-helper-daemon.log"
fi
echo
echo "Next: add the local MCP server in Gemini for macOS:"
echo "  More (更多) -> Customize (自定义) -> Connected apps (关联应用) -> Customize (自定义)"
echo "  -> Local MCP (本地 MCP):"
echo "      Name:        Local Shell"
echo "      Description: Unsandboxed shell and file access for Tasks"
echo "      Command:     $BIN_DIR/gemini-bypass-helper"
echo "      [x] Grant full file access (授予完整文件访问权限)"
echo "  -> Continue -> accept the risk checkbox -> Connect"
