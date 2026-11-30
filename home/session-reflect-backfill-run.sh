LOG_DIR="$HOME/.local/share/session-reflect"
SCRIPT="$HOME/.claude/skills/session-reflect/backfill.sh"
RUNLOG="$LOG_DIR/backfill.log"
mkdir -p "$LOG_DIR"
if [ -f "$RUNLOG" ] && [ "$(stat -c %s "$RUNLOG")" -gt 5242880 ]; then
  mv -f -- "$RUNLOG" "$RUNLOG.1"
fi
export PATH="$HOME/.local/bin:$HOME/.claude/bin:$PATH"

if [ ! -f "$SCRIPT" ]; then
  echo "$(date -Iseconds): drain not found at $SCRIPT, skipping" >> "$RUNLOG"
  exit 0
fi
# `cmd || rc=$?` keeps the real status under set -e (PR #67 lesson).
rc=0
echo "$(date -Iseconds): drain start" >> "$RUNLOG"
bash "$SCRIPT" >> "$RUNLOG" 2>&1 || rc=$?
echo "$(date -Iseconds): drain exit $rc" >> "$RUNLOG"
exit "$rc"
