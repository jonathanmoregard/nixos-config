RUNLOG="$HOME/.local/share/ai-router/ranking.log"
OUTCOME="$HOME/.local/state/ai-router/ranking.last-run.json"

# Journal marker FIRST and unconditionally — this line is the
# testable contract (tests/base.nix greps for it) and works
# headless. The outcome document is echoed too so triage from the
# journal alone has the exit code and timestamps.
echo "ai-router ranking updater failed — inspect: journalctl --user -u ai-router-ranking ; tail $RUNLOG ; outcome: $OUTCOME"
if [ -r "$OUTCOME" ]; then
  echo "last-run outcome: $(cat "$OUTCOME")"
fi
if ! notify-send -u critical "ai-router ranking FAILED" \
  "ai-router-ranking.service exited non-zero. Details: journalctl --user -u ai-router-ranking ; tail $RUNLOG"; then
  echo "notify-send failed (no notification daemon on session bus?) — failure recorded in journal + $OUTCOME only"
fi
