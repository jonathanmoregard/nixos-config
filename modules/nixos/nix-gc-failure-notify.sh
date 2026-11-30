result="${MONITOR_SERVICE_RESULT:-unknown}"
status="${MONITOR_EXIT_STATUS:-unknown}"
echo "nix-gc FAILED (result=$result status=$status): scheduled GC did not run; inspect: journalctl -u nix-gc.service -n 100"

mkdir -p -- @failuresDir@
chmod 0755 -- @failuresDir@
tmp=$(mktemp @failuresDir@/.nix-gc.XXXXXX)
jq -n \
  --arg unit nix-gc.service \
  --arg result "$result" \
  --arg status "$status" \
  --arg invocation "${MONITOR_INVOCATION_ID:-}" \
  --arg failed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg summary "Scheduled Nix garbage collection failed; no scheduled GC runs until this is fixed (the keep-recent pin step fails closed)." \
  --arg inspect "journalctl -u nix-gc.service -n 100" \
  '{unit: $unit, result: $result, exit_status: $status, invocation_id: $invocation, failed_at: $failed_at, summary: $summary, inspect: $inspect}' \
  > "$tmp"
chmod 0644 -- "$tmp"
mv -f -- "$tmp" @record@
echo "nix-gc-failure-notify: recorded @record@"
