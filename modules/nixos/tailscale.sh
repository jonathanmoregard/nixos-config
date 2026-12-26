state=""
for _ in $(seq 60); do
  state=$(tailscale status --json 2>/dev/null | jq -r '.BackendState // empty' || true)
  # Only the transient startup states are worth waiting on;
  # NeedsLogin/Stopped won't change without a human.
  case "$state" in
    ""|NoState|Starting) sleep 5 ;;
    *) break ;;
  esac
done
if [ "$state" != Running ]; then
  echo "tailscale not running (state: ${state:-unknown}); skipping funnel"
  exit 0
fi
tailscale funnel --bg @port@
tailscale funnel status
