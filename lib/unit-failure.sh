# unit-failure — one failure record for every unit on this host. See
# lib/unit-failure.nix for how a unit opts in.
#
#   unit-failure record system|user NAME SPEC
#       ExecStopPost=+ of unit NAME. SERVICE_RESULT/EXIT_STATUS/INVOCATION_ID
#       come from systemd. A run that exited 0 clears the record. A run that
#       proves nothing leaves it as it was: a skip (SuccessExitStatus,
#       ExecCondition) or a stop mid-run (shutdown, logout, deploy restart),
#       seen as the run ending on one of systemd's clean-exit signals
#       (systemd.exec(5): HUP INT TERM PIPE), raw or as a shell's 128+n.
#       Anything else, a TimeoutStartSec kill (result=timeout) included,
#       writes it.
#   unit-failure toast-watch
#       User session: toast each system record not toasted yet, now and
#       after every later change to the record directory.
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

  case "$result:$status" in
    success:0) rm -f -- "$rec"; return 0 ;;
    success:* | exec-condition:*) return 0 ;;
    signal:HUP | signal:INT | signal:TERM | signal:PIPE | exit-code:129 | exit-code:130 | exit-code:141 | exit-code:143)
      echo "$unit stopped mid-run (result=$result status=$status); record left as it was"
      return 0 ;;
  esac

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

# One watch held across every scan, not a path unit: a path unit drops its
# watch while the service it started runs, so a record renamed in during a
# scan was never toasted, and a burst of changes hit the service's start
# limit, which stopped the path unit for the rest of the session. The kernel
# queues what lands during a scan; the first scan runs once the watch is up.
toast_watch() {
  local line
  while IFS= read -r line; do
    [ "$line" = "Setting up watches." ] || toast_new
  done < <(inotifywait -m -e moved_to -e close_write --format %f @systemDir@ 2>&1)
  echo "unit-failure: watch on @systemDir@ ended"
  return 1
}

case "${1:-}" in
  record) shift; [ "$#" -eq 3 ] || { echo "usage: unit-failure record system|user NAME SPEC" >&2; exit 64; }; record "$@" ;;
  toast-watch) toast_watch ;;
  *) echo "usage: unit-failure record system|user NAME SPEC | toast-watch" >&2; exit 64 ;;
esac
