#!/bin/sh
set -eu
DIR="$(cd "$(dirname "$0")" && pwd)"
if pgrep -x gemini-task-shell-helper >/dev/null 2>&1; then exit 0; fi
exec /usr/bin/open -a Terminal "$DIR/start-helper.command"
