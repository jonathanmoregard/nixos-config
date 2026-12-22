set -uo pipefail

echo "aggregator-schema-health FAILED (result=${MONITOR_SERVICE_RESULT:-unknown} status=${MONITOR_EXIT_STATUS:-unknown}) — inspect: journalctl --user -u aggregator-schema-health.service -n 100"

state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/aggregator"
spoke_marker="$state_dir/last-announced-invocation"
down_stamp="$state_dir/detector-down-notified"

# (1) Did the check already announce this run? It stamps its $INVOCATION_ID
# when it announces, and systemd passes the triggering unit's id as
# $MONITOR_INVOCATION_ID. A match means the verdict is already toasted under
# its own debounce. Matched exactly, not by exit status: a script that dies
# under `set -e` before announcing also exits non-zero, and that is the case to
# report. Fails open: an extra toast is recoverable, a swallowed one is not.
spoke=""
if [ -n "${MONITOR_INVOCATION_ID:-}" ] && [ -r "$spoke_marker" ]; then
  spoke="$(@coreutils@/bin/cat "$spoke_marker" 2>/dev/null)" || spoke=""
fi
if [ -n "$spoke" ] && [ "$spoke" = "${MONITOR_INVOCATION_ID:-}" ]; then
  echo "the check announced its own verdict for this run (invocation $spoke) — already in the journal above and toasted under its own 24h debounce; not raising a second notification"
  exit 0
fi

# (2) The check died without announcing. Its own 24h debounce, cleared by the
# health script on the next healthy run.
if [ -n "$(@findutils@/bin/find "$down_stamp" -mmin -1440 2>/dev/null)" ]; then
  echo "desktop notification suppressed — already notified within 24h (stamp: $down_stamp). Failure is in the journal above."
  exit 0
fi

if @notifyCommand@ -u critical -a aggregator \
  "aggregator recall detector FAILED" \
  "aggregator-schema-health could not complete, so nothing is currently watching whether recall works. Inspect: journalctl --user -u aggregator-schema-health.service -n 100"; then
  @coreutils@/bin/mkdir -p "$state_dir" 2>/dev/null
  @coreutils@/bin/touch "$down_stamp" 2>/dev/null
else
  # Not arming the debounce on an undelivered popup: a toast nobody saw
  # must not buy a day of silence, so the next failing tick tries again.
  echo "notify-send failed (no notification daemon on session bus?) — failure recorded in journal only. NOT arming the 24h debounce."
fi
