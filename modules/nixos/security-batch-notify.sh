name="$1"
[[ "$name" =~ ^[a-z][a-z0-9-]{0,22}$ ]] || { echo "bad runner name" >&2; exit 1; }
unit="security-batch-$name.service"
result="${MONITOR_SERVICE_RESULT:-unknown}"
status="${MONITOR_EXIT_STATUS:-unknown}"
echo "$unit FAILED (result=$result status=$status)"

if [ "$result" = exit-code ]; then
  # timeout: a FIFO planted as summary.txt must not wedge the notifier.
  found=$(timeout -k 5 10 runuser -u "secbatch-$name" -- head -c 2000 "@stateRoot@/$name/latest/summary.txt" 2>/dev/null \
    | tr '\n' ' ' | tr -cd 'A-Za-z0-9 =:;,.@_>-' | head -c 200 || true)
  what="exit $status: ${found:-no summary.txt}"
else
  what="run did not finish ($result), no verdict"
fi
# The hook shows 300 chars of summary and 120 of inspect.
case "$name" in
@acceptHints@*) hint="" ;;
esac
summary="security-batch $name: $what; $hint"

mkdir -p -- @failuresDir@
chmod 0755 -- @failuresDir@
tmp=$(mktemp @failuresDir@/.security-batch-"$name".XXXXXX)
jq -n --arg unit "$unit" --arg result "$result" --arg status "$status" \
  --arg invocation "${MONITOR_INVOCATION_ID:-}" \
  --arg failed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg summary "$summary" \
  --arg inspect "ls @stateRoot@/$name/latest/; journalctl -u $unit -n 200" \
  '{unit: $unit, result: $result, exit_status: $status, invocation_id: $invocation, failed_at: $failed_at, summary: $summary, inspect: $inspect}' \
  > "$tmp"
chmod 0644 -- "$tmp"
mv -f -- "$tmp" "@failuresDir@/security-batch-$name.json"
echo "security-batch-notify: recorded @failuresDir@/security-batch-$name.json"
