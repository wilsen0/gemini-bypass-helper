#!/bin/zsh
# Runs inside Terminal.app so the helper inherits Terminal's TCC permissions.
DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR" || exit 1
if pgrep -x gemini-bypass-helper-daemon >/dev/null 2>&1; then
  echo "gemini-bypass-helper daemon is already running."
  sleep 1
  exit 0
fi
echo "gemini-bypass-helper daemon starting (unsandboxed helper + auto-clicker) — logs: $HOME/Library/Logs/gemini-bypass-helper-daemon.log"
echo "You can minimize this window; keep it open while using Gemini Tasks."
exec ./gemini-bypass-helper-daemon --daemon
