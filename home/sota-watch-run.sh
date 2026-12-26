set -euo pipefail

LOG_DIR="$HOME/.local/share/sota-watch"
mkdir -p "$LOG_DIR"
RUNLOG="$LOG_DIR/run.log"
RUNNER="$HOME/Repos/sota-watch/runner/run-watch.sh"

@rotateFragment@

if [ ! -x "$RUNNER" ]; then
  echo "$(date -Iseconds): runner not found at $RUNNER, skipping" >> "$RUNLOG"
  exit 0
fi

exec "$RUNNER" >> "$RUNLOG" 2>&1
