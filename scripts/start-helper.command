#!/bin/zsh
# Runs inside Terminal.app so the helper inherits Terminal's TCC permissions.
DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR" || exit 1
if pgrep -x gemini-task-shell-helper >/dev/null 2>&1; then
  echo "gemini-task-shell helper is already running."
  sleep 1
  exit 0
fi
echo "gemini-task-shell helper starting — logs: $HOME/Library/Logs/gemini-task-shell-helper.log"
echo "You can minimize this window; keep it open while using Gemini Tasks."
exec ./gemini-task-shell-helper --helper
