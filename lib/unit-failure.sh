# unit-failure — one failure record for every unit on this host. See
# lib/unit-failure.nix for how a unit opts in.
#
#   unit-failure record system|user NAME SPEC
#       ExecStopPost=+ of unit NAME. SERVICE_RESULT/EXIT_STATUS/INVOCATION_ID
#       come from systemd. A run that exited 0 clears the record; a skip
#       (SuccessExitStatus) or a stop mid-run proves nothing and leaves it;
#       anything else writes it.
#   unit-failure toast-new
#       User session: toast each system record not toasted yet.
#
# Record (read by ~/.claude/hooks/unit-failure-health.py at SessionStart):
# unit, result, exit_status, invocation_id, failed_at, summary, inspect.
# Written to a dot-file and renamed, so a reader never sees half a record.

toast() {
  local rec=$1 unit summary inspect
  unit=$(jq -r .unit "$rec")
  summary=$(jq -r .summary "$rec" | head -c 300)
  inspect=$(jq -r .inspect "$rec")
  echo "unit-failure: toast $unit"
  if ! notify-send -u critical -a unit-failure "$unit FAILED" "$summary Inspect: $inspect"; then
    echo "notify-send failed (no notification daemon on the session bus?); $rec still reaches Claude"
  fi
}

record() {
  local mode=$1 name=$2 spec=$3 dir dir_mode file_mode scope
  case "$mode" in
    system) dir=@systemDir@ dir_mode=0755 file_mode=0644 scope="" ;;
    user) dir="$HOME/.local/state/claude-unit-failures" dir_mode=0700 file_mode=0600 scope="--user " ;;
    *) echo "unit-failure: bad mode $mode" >&2; exit 64 ;;
  esac
  local unit="$name.service" rec="$dir/$name.json"
  local result="${SERVICE_RESULT:-unknown}" status="${EXIT_STATUS:-unknown}"

  if [ "$result" = success ]; then
    if [ "$status" = 0 ]; then
      rm -f -- "$rec"
    fi
    return 0
  fi

  local summary inspect
  if [ "$(jq -r 'has("summaryCommand")' "$spec")" = true ]; then
    local -a cmd
    mapfile -t cmd < <(jq -r '.summaryCommand[]' "$spec")
    summary=$("${cmd[@]}") || summary="$unit failed (its summary command failed too)"
  else
    summary=$(jq -r .summary "$spec")
  fi
  inspect=$(jq -r --arg default "journalctl ${scope}-u $unit -n 100" '.inspect // $default' "$spec")
  echo "$unit FAILED (result=$result status=$status): $summary — inspect: $inspect"

  mkdir -p -- "$dir"
  chmod "$dir_mode" -- "$dir"
  tmp=$(mktemp "$dir/.$name.XXXXXX")
  trap 'rm -f -- "$tmp"' EXIT
  jq -n \
    --arg unit "$unit" \
    --arg result "$result" \
    --arg status "$status" \
    --arg invocation "${INVOCATION_ID:-}" \
    --arg failed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg summary "$summary" \
    --arg inspect "$inspect" \
    '{unit: $unit, result: $result, exit_status: $status, invocation_id: $invocation, failed_at: $failed_at, summary: $summary, inspect: $inspect}' \
    > "$tmp"
  chmod "$file_mode" -- "$tmp"
  mv -f -- "$tmp" "$rec"
  echo "unit-failure: recorded $rec"

  if [ "$mode" = user ] && [ "$(jq -r .toast "$spec")" = true ]; then
    # Offline → no toast; see home/network-online-script.nix.
    if [ "$(jq -r .quietOffline "$spec")" = true ] && ! network-online; then
      echo "network offline — desktop notification suppressed"
    else
      toast "$rec"
    fi
  fi
}

# Seen = this record's failed_at + invocation id, so a rewrite of the same
# record never toasts twice and a new failure always does.
toast_new() {
  local seen="${XDG_STATE_HOME:-$HOME/.local/state}/unit-failure-toast" rec name key
  mkdir -p -- "$seen"
  for rec in @systemDir@/*.json; do
    [ -e "$rec" ] || continue
    name=$(basename "$rec" .json)
    if ! key=$(jq -r '"\(.failed_at) \(.invocation_id)"' "$rec"); then
      echo "unit-failure: unreadable record $rec"
      continue
    fi
    if [ "$(cat "$seen/$name" 2>/dev/null)" = "$key" ]; then
      continue
    fi
    toast "$rec"
    printf '%s\n' "$key" > "$seen/$name"
  done
}

case "${1:-}" in
  record) shift; [ "$#" -eq 3 ] || { echo "usage: unit-failure record system|user NAME SPEC" >&2; exit 64; }; record "$@" ;;
  toast-new) toast_new ;;
  *) echo "usage: unit-failure record system|user NAME SPEC | toast-new" >&2; exit 64 ;;
esac
