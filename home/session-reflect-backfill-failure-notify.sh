RUNLOG="$HOME/.local/share/session-reflect/backfill.log"
RECORD="$HOME/.claude/reflections/backfill/last-run.json"
echo "session-reflect backfill drain failed — inspect: journalctl --user -u session-reflect-backfill ; tail $RUNLOG ; record: $RECORD"
if [ -r "$RECORD" ]; then
  echo "last-run record: $(cat "$RECORD")"
fi
if ! notify-send -u critical "Reflection backfill FAILED" \
  "session-reflect-backfill.service exited non-zero. journalctl --user -u session-reflect-backfill"; then
  echo "notify-send failed (no notification daemon?) — failure recorded in journal + $RECORD only"
fi
