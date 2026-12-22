set -uo pipefail

# Built from $HOME at runtime: a literal home path fails tests/base.nix.
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/aggregator"
stamp="$state_dir/schema-skew-notified"
# The OnFailure notifier's 24h stamp; a healthy run clears it.
down_stamp="$state_dir/detector-down-notified"
# Written on every announcement, so the OnFailure notifier toasts only when the
# check died without one.
spoke_marker="$state_dir/last-announced-invocation"
# An AGGREGATOR_SCHEMA_PROBE override must name an executable: it is exec'd,
# so a .py path is reported UNVERIFIED, not run. The SessionStart hook's
# variable of the same name accepts .py; the two never share a process.
probe="${AGGREGATOR_SCHEMA_PROBE:-@probeBin@}"

notify() {
  # Journal first: it works without a notification daemon, and the VM test
  # asserts on it.
  echo "aggregator schema health: $1"
  echo "$2"

  # Before the toast: announced means the journal has it. A verdict whose toast
  # was debounced still counts as announced.
  mkdir -p "$state_dir" || true
  printf '%s\n' "${INVOCATION_ID:-none}" > "$spoke_marker" || true

  # Fails open: an unreadable stamp means toast.
  if [ -n "$(find "$stamp" -mmin -1440 2>/dev/null)" ]; then
    echo "desktop notification suppressed — already notified within 24h"
    return 0
  fi

  if @notifyCommand@ -u critical -a aggregator "$1" "$2"; then
    # Armed only after a successful send, so a failed notify retries next tick.
    mkdir -p "$state_dir" || true
    touch "$stamp" || true
  else
    echo "notify-send failed (no notification daemon on session bus?) — recorded in journal only"
  fi
}

if [ ! -x "$probe" ]; then
  # Only a bad AGGREGATOR_SCHEMA_PROBE gets here: the default is in this unit's
  # closure. Exit 30, could not measure, like the probe; 1 and 2 mean the
  # detector itself crashed.
  notify "aggregator recall health UNVERIFIED" \
    "The schema-skew probe at $probe is missing or not executable, so whether aggregator recall works is unknown. It is the aggregator package's aggregator-schema-probe console script; AGGREGATOR_SCHEMA_PROBE, if set, must name an executable."
  exit 30
fi

# The probe's exit code is the verdict: 0 fine, 10 writer behind, 20 cache
# behind the reader, 30 could not measure. writeShellApplication sets errexit,
# which would abort on every unhealthy verdict, so it is off for this call.
# Not `if ! cmd; then rc=$?`: rc is then 0.
set +e
summary=$("$probe" --text 2>&1)
rc=$?
set -e

if [ "$rc" -eq 0 ]; then
  # Verified healthy, the only exit 0, and silent. Clear both stamps so the next
  # fault toasts at once; the detector-down stamp is cleared here because its
  # OnFailure notifier never sees a healthy run.
  rm -f "$stamp" "$down_stamp" "$spoke_marker" || true
  exit 0
fi

case "$rc" in
  20) headline="AGGREGATOR RECALL IS DEAD" ;;
  10) headline="aggregator recall will break on the next ingest tick" ;;
  30) headline="aggregator recall health UNVERIFIED" ;;
  # An unknown code is announced, never assumed benign.
  *)  headline="aggregator schema probe returned unrecognised status $rc" ;;
esac

notify "$headline" "$summary"

exit "$rc"
