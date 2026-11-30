result="${MONITOR_SERVICE_RESULT:-unknown}"
status="${MONITOR_EXIT_STATUS:-unknown}"
echo "claude-settings-sync FAILED (result=$result status=$status): merged claude-config settings are not reaching @live@; inspect: journalctl -u claude-settings-sync.service -n 50"
mkdir -p -- @failuresDir@
chmod 0755 -- @failuresDir@
tmp=$(mktemp @failuresDir@/.claude-settings-sync.XXXXXX)
jq -n \
  --arg unit claude-settings-sync.service \
  --arg result "$result" \
  --arg status "$status" \
  --arg invocation "${MONITOR_INVOCATION_ID:-}" \
  --arg failed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg summary "Merged claude-config settings.json changes are not reaching ~/.claude/settings.json; the live file was left unchanged." \
  --arg inspect "journalctl -u claude-settings-sync.service -n 50" \
  '{unit: $unit, result: $result, exit_status: $status, invocation_id: $invocation, failed_at: $failed_at, summary: $summary, inspect: $inspect}' \
  > "$tmp"
chmod 0644 -- "$tmp"
mv -f -- "$tmp" @record@
echo "claude-settings-sync-failure-notify: recorded @record@"
