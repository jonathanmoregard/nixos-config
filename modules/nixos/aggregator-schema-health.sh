set -uo pipefail

# Resolved at runtime, never spelled literally — see the header.
state_dir="${XDG_STATE_HOME:-$HOME/.local/state}/aggregator"
stamp="$state_dir/schema-skew-notified"
# The OnFailure notifier's own 24h stamp, cleared here on recovery —
# see clear_stamps().
down_stamp="$state_dir/detector-down-notified"
# Written whenever this script ANNOUNCES, so the OnFailure notifier can
# tell "the check spoke and then failed on its verdict" from "the check
# died without saying anything" — the only case its toast is for.
spoke_marker="$state_dir/last-announced-invocation"
# The packaged probe, a store path from the same derivation as the
# writer named in AGGREGATOR_WRITER_BIN. It rediscovers the reader
# itself from ~/.claude.json. The override is an escape hatch and must
# name an EXECUTABLE — it is exec'd, not handed to an interpreter. The
# Claude Code SessionStart hook reads a variable of the same name from
# ITS OWN environment and additionally accepts a bare .py file; the two
# never share a process, so this unit's contract is the narrower one
# and a .py path here is announced as UNVERIFIED, never run.
probe="${AGGREGATOR_SCHEMA_PROBE:-@probeBin@}"

notify() {
  # Journal FIRST and unconditionally: a headless boot or a session with
  # no notification daemon must still leave a diagnosable record, and
  # the journal marker is what the VM lane asserts on because it works
  # without a notification daemon.
  echo "aggregator schema health: $1"
  echo "$2"

  # Recorded here, NOT after the toast: "announced" means the journal
  # has it, which is the channel that cannot fail. A verdict whose toast
  # was debounced away has still been announced, and the OnFailure
  # notifier must not toast about it a second time.
  mkdir -p "$state_dir" || true
  printf '%s\n' "${INVOCATION_ID:-none}" > "$spoke_marker" || true

  # Debounce. Fails OPEN on an unreadable stamp — if we cannot tell
  # whether we already spoke, speak. A missed toast is recoverable; a
  # suppressed one on a fault nobody knows about is the whole incident.
  if [ -n "$(find "$stamp" -mmin -1440 2>/dev/null)" ]; then
    echo "desktop notification suppressed — already notified within 24h"
    return 0
  fi

  if @notifyCommand@ -u critical -a aggregator "$1" "$2"; then
    # Armed ONLY after a successful send, so a failed notify retries on
    # the next tick instead of being debounced into silence.
    mkdir -p "$state_dir" || true
    touch "$stamp" || true
  else
    echo "notify-send failed (no notification daemon on session bus?) — recorded in journal only"
  fi
}

if [ ! -x "$probe" ]; then
  # The detector's own machinery is missing. With the packaged default
  # this can only be a bad AGGREGATOR_SCHEMA_PROBE override — the store
  # path is in this unit's closure and cannot be absent while the unit
  # exists — but it is announced, not swallowed, all the same: a check
  # that goes quiet when it cannot run is indistinguishable from one
  # reporting good news, and exiting non-zero routes it into OnFailure
  # as a second backstop.
  #
  # Exit 30, the probe's own UNKNOWN code, and not the ad-hoc 1 this
  # used to be: "the probe is absent" IS could-not-measure, so it
  # should be indistinguishable from every other could-not-measure to
  # anything reading the exit status. It also leaves 1 and 2 meaning
  # "the detector itself crashed", which is the distinction
  # schema_probe.py's exit-code table is built around.
  notify "aggregator recall health UNVERIFIED" \
    "The schema-skew probe at $probe is missing or not executable, so whether aggregator recall works is unknown. It is the aggregator package's aggregator-schema-probe console script; AGGREGATOR_SCHEMA_PROBE, if set, must name an executable."
  exit 30
fi

# The probe's exit code IS the verdict: 0 fine, 10 writer behind
# (will-rot), 20 cache behind the reader (recall dead now), 30 could not
# measure. writeShellApplication turns errexit ON by default, which
# would abort here on every unhealthy verdict — i.e. the detector would
# die precisely when it had something to report — so it is disabled for
# this one call and restored immediately after. Deliberately NOT the
# `if ! cmd; then rc=$?` shape, which bash zeroes (the PR #67 incident).
set +e
summary=$("$probe" --text 2>&1)
rc=$?
set -e

if [ "$rc" -eq 0 ]; then
  # Healthy — and VERIFIED healthy, which after this change is the only
  # thing that exits 0. Silent by design: a detector that speaks every
  # hour is one nobody reads on the hour it matters. Clear both debounce
  # stamps so the NEXT incident is announced immediately rather than
  # being suppressed by one left over from the last. The detector-down
  # stamp is cleared from HERE because its own notifier never sees a
  # healthy run — OnFailure only ever fires on failure — which is the
  # gap mkFailureNotify has upstream and this unit can close.
  rm -f "$stamp" "$down_stamp" "$spoke_marker" || true
  exit 0
fi

case "$rc" in
  20) headline="AGGREGATOR RECALL IS DEAD" ;;
  10) headline="aggregator recall will break on the next ingest tick" ;;
  30) headline="aggregator recall health UNVERIFIED" ;;
  # An exit code this script does not know. Per the rule this whole unit
  # is built on, an unrecognised verdict is announced, never assumed
  # benign — the probe grew a state and this case is how we find out.
  *)  headline="aggregator schema probe returned unrecognised status $rc" ;;
esac

notify "$headline" "$summary"

# THE VERDICT IS THE EXIT STATUS. This was `exit 0`, which is how a
# detector that had never once been able to pass still recorded
# Result=success on every run for a day and never fired OnFailure. An
# UNVERIFIED or unhealthy result must be distinguishable to systemd from
# a verified-healthy one, and this is where that happens.
exit "$rc"
