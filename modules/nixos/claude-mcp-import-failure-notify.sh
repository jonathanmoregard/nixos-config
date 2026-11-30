result="${MONITOR_SERVICE_RESULT:-unknown}"
status="${MONITOR_EXIT_STATUS:-unknown}"
echo "claude-mcp-import FAILED (result=$result status=$status): the managed MCP server list is not reaching @live@; inspect: journalctl -u claude-mcp-import.service -n 50"
mkdir -p -- @failuresDir@
chmod 0755 -- @failuresDir@
tmp=$(mktemp @failuresDir@/.claude-mcp-import.XXXXXX)
trap 'rm -f -- "$tmp"' EXIT
jq -n \
  --arg unit claude-mcp-import.service \
  --arg result "$result" \
  --arg status "$status" \
  --arg invocation "${MONITOR_INVOCATION_ID:-}" \
  --arg failed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg summary "Managed mcp-servers.json changes are not reaching ~/.claude.json; the live MCP server list is stale." \
  --arg inspect "journalctl -u claude-mcp-import.service -n 50" \
  '{unit: $unit, result: $result, exit_status: $status, invocation_id: $invocation, failed_at: $failed_at, summary: $summary, inspect: $inspect}' \
  > "$tmp"
chmod 0644 -- "$tmp"
mv -f -- "$tmp" @record@
echo "claude-mcp-import-failure-notify: recorded @record@"
