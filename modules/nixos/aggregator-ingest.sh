set -euo pipefail

# No checkout guard any more, and that absence is the point: the code
# is a store path in this unit's own closure, so it cannot be missing
# while the unit exists. The guard it replaces ("repo not found at
# ...") only ever protected against the working-tree dependency this
# change removed. NOTE: nothing in this script may spell a path under
# the home directory, not even in a comment — tests/base.nix greps
# the generated text, deliberately without parsing shell syntax.

# CA bundle guard. The unit sets SSL_CERT_FILE (see the TLS note in
# the header); this asserts the value still resolves to a non-empty
# file before any source opens a socket. Deliberately loud rather
# than best-effort: a missing bundle degrades to zero trusted roots,
# and zero trusted roots does not look like a config error in the
# journal — it looks like every HTTPS host on the internet suddenly
# serving a self-signed certificate, which is exactly the wrong
# investigation to send a human on. `:-` so a hand-run of this script
# outside systemd reports the same diagnosis instead of tripping
# `set -u` with an unbound-variable trace.
ca_bundle="${SSL_CERT_FILE:-}"
if [ -z "$ca_bundle" ] || [ ! -s "$ca_bundle" ]; then
  echo "aggregator-ingest: no usable CA bundle (SSL_CERT_FILE='$ca_bundle') — every HTTPS source would fail CERTIFICATE_VERIFY_FAILED against an empty trust store" >&2
  exit 1
fi

# Network wait. Persistent=true fires a missed tick the instant the
# user manager thaws after suspend — observed 2026-09-23: resume at
# 17:39:36.43, ingest started 17:39:36.47, and github (4x `gh api`
# exit 1) plus ticktick (`Name or service not known`) failed before
# Wi-Fi reassociated, exiting 3 and firing a CRITICAL toast for a
# non-problem. `After=network-online.target` cannot fix this: that is
# a SYSTEM target the user manager does not see, and it is reached
# once per boot, not per resume.
#
# So probe what the network sources actually need — DNS plus a TCP
# route to the internet — with a bash /dev/tcp connect to GitHub's API
# (the host the github source calls anyway). Bounded: if the host is
# genuinely offline, run regardless after the budget, because seven of
# the nine sources are local and still worth indexing; the network
# sources then fail and report exactly as before.
# Budget is wall-clock (bash SECONDS), so a probe that hangs to its
# own 5s timeout still counts against it.
wait_budget="${AGGREGATOR_NETWORK_WAIT_SEC:-120}"
wait_start=$SECONDS
while true; do
  if timeout 5 bash -c ': </dev/tcp/api.github.com/443' 2>/dev/null; then
    if [ $((SECONDS - wait_start)) -gt 0 ]; then
      echo "aggregator-ingest: network reachable after $((SECONDS - wait_start))s wait" >&2
    fi
    break
  fi
  if [ $((SECONDS - wait_start)) -ge "$wait_budget" ]; then
    echo "aggregator-ingest: network not reachable after $((SECONDS - wait_start))s (api.github.com:443) — running anyway; network sources will report errors" >&2
    # The run will exit 3 on the network sources alone. Drop the
    # in-process notifier for this run so being offline does not
    # raise a CRITICAL toast; the OnFailure notifier applies the
    # same offline gate. The next online run re-reports anything
    # still wrong, staleness included (recomputed per run).
    echo "aggregator-ingest: offline run — in-process desktop notifier disabled" >&2
    unset AGGREGATOR_NOTIFY_COMMAND
    break
  fi
  sleep 2
done

# `exec`, so the CLI's exit status IS the unit's exit status with no
# wrapper in between. That matters for the aggregator's exit-code
# contract: 0 clean, 2 usage error, 3 completed with errors (a
# PARTIALLY successful run still exits 3, deliberately). 3 must reach
# systemd unaltered so the unit fails and OnFailure fires. Capturing
# the status by hand to log a friendlier line is exactly the shape
# that produced the PR #67 incident (`if ! cmd; then rc=$?` — bash
# zeroes rc), so we do not; the CLI already prints its own error
# lines to the journal ahead of exiting.
#
# No --notify: AGGREGATOR_NOTIFY_COMMAND in the unit environment
# installs the notifier on its own. No --stale-after-days: the
# aggregator's default of 14 days is half an export-refresh cycle,
# which is the intended cadence here.
exec @aggregatorBin@ ingest --all
