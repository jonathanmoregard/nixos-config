failure_file="${XDG_STATE_HOME:-$HOME/.local/state}/ai-client-config-sync/last-failure"
details="failure details unavailable"
if [ -r "$failure_file" ]; then
  details=$(tr '\n' ' ' < "$failure_file")
fi
echo "ai-client-config sync failed: $details" >&2
# Offline → no toast; see home/network-online-script.nix.
if ! network-online; then
  echo "network offline — desktop notification suppressed" >&2
  exit 0
fi
notify-send --urgency=critical \
  "Claude to Codex sync failed" \
  "See $failure_file" || true
