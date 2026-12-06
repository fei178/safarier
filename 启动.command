#!/bin/bash
set -u
cd "$(dirname "$0")"

# Keep the development preview separate from an installed Safarier instance.
export SAFARIER_HOME="$HOME/Library/Application Support/Safarier Preview"
LOG_DIR="$HOME/Library/Logs"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/Safarier Preview.log"

# Build and launch independently so this Finder launcher can exit right away.
nohup ./scripts/dev.sh >> "$LOG_FILE" 2>&1 < /dev/null &
disown 2>/dev/null || true
exit 0
