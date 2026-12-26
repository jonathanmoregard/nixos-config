set -euo pipefail

# Nothing in this script may spell a path under the home directory, not even in
# a comment: tests/base.nix greps the generated text.

# A missing CA bundle leaves zero trusted roots, which looks like every HTTPS
# host serving a self-signed certificate, so fail here with the real cause.
# `:-` so a run outside systemd reports this instead of tripping `set -u`.
ca_bundle="${SSL_CERT_FILE:-}"
if [ -z "$ca_bundle" ] || [ ! -s "$ca_bundle" ]; then
  echo "aggregator-ingest: no usable CA bundle (SSL_CERT_FILE='$ca_bundle') — every HTTPS source would fail CERTIFICATE_VERIFY_FAILED against an empty trust store" >&2
  exit 1
fi

# Persistent=true fires a missed tick the instant the user manager thaws after
# suspend, before Wi-Fi is back. network-online.target cannot help: it is a
# system target, reached once per boot. So probe a TCP connect to the host the
# github source calls, and run anyway after the budget, since most sources are
# local. The budget is wall-clock, so a probe that hangs to its timeout counts.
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
    # The network sources alone would exit 3; being offline should not raise a
    # critical toast. The failure record applies the same offline gate.
    echo "aggregator-ingest: offline run — in-process desktop notifier disabled" >&2
    unset AGGREGATOR_NOTIFY_COMMAND
    break
  fi
  sleep 2
done

# `exec` so the CLI's exit status (0 clean, 2 usage error, 3 completed with
# errors) reaches systemd unaltered and a run with errors fails the unit. Do
# not capture it to log it: after `if ! cmd; then rc=$?`, rc is 0.
# AGGREGATOR_NOTIFY_COMMAND in the environment installs the notifier, so no
# --notify; --stale-after-days keeps the aggregator's default.
exec @aggregatorBin@ ingest --all
