set -uo pipefail

echo "aggregator ingest run FAILED — inspect: journalctl --user -u aggregator-ingest.service -n 200"
# Offline → no toast; see home/network-online-script.nix.
if ! @networkOnline@/bin/network-online; then
  echo "network offline — desktop notification suppressed"
  exit 0
fi
if ! @notifyCommand@ -u critical -a aggregator \
  "aggregator ingest FAILED" \
  "The all-sources ingest run exited non-zero. Likely: GitHub App host token missing or stale (systemctl --user start gh-token.service), no usable CA bundle, or a run that ended with errors (exit 3). Details: journalctl --user -u aggregator-ingest.service -n 200"; then
  echo "notify-send failed (no notification daemon on session bus?) — failure recorded in journal only"
fi
