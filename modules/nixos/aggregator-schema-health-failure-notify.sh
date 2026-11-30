set -uo pipefail

echo "aggregator-schema-health FAILED (result=${MONITOR_SERVICE_RESULT:-unknown} status=${MONITOR_EXIT_STATUS:-unknown}) — inspect: journalctl --user -u aggregator-schema-health.service -n 100"

state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/aggregator"
spoke_marker="$state_dir/last-announced-invocation"
down_stamp="$state_dir/detector-down-notified"

# (1) Did the check already speak about THIS run? It stamps its own
# $INVOCATION_ID whenever it announces, and systemd hands us the
# triggering unit's invocation id in $MONITOR_INVOCATION_ID (verified on
# dellan: the two ids are byte-identical). Matching ids mean the verdict
# is already in the journal and already toasted under its own 24h
# debounce, so a second critical toast about the same fault would be pure
# nag — and nag is what gets a channel muted.
#
# Exact rather than heuristic on purpose. Branching on the exit status
# instead would misread the one case that matters most: a script that
# dies under `set -e` BEFORE announcing also exits non-zero with
# result=exit-code, and suppressing the toast there would silence the
# detector-is-down report entirely.
#
# Fails OPEN in every direction — unset id, unreadable marker, no match —
# because an extra toast is recoverable and a swallowed one is the
# incident.
spoke=""
if [ -n "${MONITOR_INVOCATION_ID:-}" ] && [ -r "$spoke_marker" ]; then
  spoke="$(@coreutils@/bin/cat "$spoke_marker" 2>/dev/null)" || spoke=""
fi
if [ -n "$spoke" ] && [ "$spoke" = "${MONITOR_INVOCATION_ID:-}" ]; then
  echo "the check announced its own verdict for this run (invocation $spoke) — already in the journal above and toasted under its own 24h debounce; not raising a second notification"
  exit 0
fi

# (2) The check died without saying anything. This IS the case worth a
# toast, and it gets its own 24h debounce so a detector that is down for
# a week reports once a day rather than every hour. Cleared by the health
# script on the next verified-healthy run, which is the recovery path
# OnFailure notifiers structurally cannot have.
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
