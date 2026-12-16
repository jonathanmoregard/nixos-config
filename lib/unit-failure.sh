# unit-failure — one failure record for every unit on this host. See
# lib/unit-failure.nix for how a unit opts in.
#
#   unit-failure record system|user NAME SPEC
#       ExecStopPost=+ of unit NAME. SERVICE_RESULT/EXIT_STATUS/INVOCATION_ID
#       come from systemd. A run that exited 0 clears the record. A run that
#       proves nothing leaves it as it was: a skip (SuccessExitStatus,
#       ExecCondition) or a run systemd was asked to stop (shutdown, logout,
#       deploy restart). Anything else, a TimeoutStartSec kill and an exit
#       that merely looks like a signal (141, 143) included, writes it.
#   unit-failure toast-watch
#       Graphical session: toast each system record not toasted yet, now and
#       after every later change to the record directory; a toast no
#       notification daemon took is retried until one does.
#
# Record (read by ~/.claude/hooks/unit-failure-health.py at SessionStart):
# unit, result, exit_status, invocation_id, failed_at, summary, inspect.
# Written to a dot-file and renamed, so a reader never sees half a record.

toast() {
  local rec=$1 unit summary inspect
  unit=$(jq -r .unit "$rec")
  summary=$(jq -r .summary "$rec" | head -c 300)
  inspect=$(jq -r .inspect "$rec")
  if ! notify-send -u critical -a unit-failure "$unit FAILED" "$summary Inspect: $inspect"; then
    echo "notify-send failed (no notification daemon on the session bus?); $rec still reaches Claude"
    return 1
  fi
  echo "unit-failure: toasted $unit"
}

# A stop or restart job queued for the unit is systemd's own word that this
# run was stopped, not that it failed. systemctl reaches the manager over its
# private socket, which outlives the D-Bus broker during shutdown; list-jobs
# has no JSON mode, its columns are ID UNIT TYPE STATE.
stop_requested() {
  local unit=$1 type
  shift
  type=$(systemctl "$@" list-jobs --no-legend --plain -- "$unit" | awk -v unit="$unit" '$2 == unit { print $3 }') || return 1
  [ "$type" = stop ] || [ "$type" = restart ]
}

record() {
  local mode=$1 name=$2 spec=$3 dir dir_mode file_mode scope
  local -a manager=()
  case "$mode" in
    system) dir=@systemDir@ dir_mode=0755 file_mode=0644 scope="" ;;
    user) dir="$HOME/.local/state/claude-unit-failures" dir_mode=0700 file_mode=0600 scope="--user " manager=(--user) ;;
    *) echo "unit-failure: bad mode $mode" >&2; exit 64 ;;
  esac
  local unit="$name.service" rec="$dir/$name.json"
  local result="${SERVICE_RESULT:-unknown}" status="${EXIT_STATUS:-unknown}"

  case "$result:$status" in
    success:0) rm -f -- "$rec"; return 0 ;;
    success:* | exec-condition:*) return 0 ;;
  esac
  if stop_requested "$unit" "${manager[@]}"; then
    echo "$unit stopped mid-run (result=$result status=$status); record left as it was"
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
      toast "$rec" || true
    fi
  fi
}

# Seen = this record's failed_at + invocation id, so a rewrite of the same
# record never toasts twice and a new failure always does. A record is marked
# seen only once a daemon took its toast; `unsent` asks the watch to retry.
unsent=0
toast_new() {
  local seen="${XDG_STATE_HOME:-$HOME/.local/state}/unit-failure-toast" rec name key
  mkdir -p -- "$seen"
  unsent=0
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
    if toast "$rec"; then
      printf '%s\n' "$key" > "$seen/$name"
    else
      unsent=1
    fi
  done
}

# One watch held across every scan, not a path unit: a path unit drops its
# watch while the service it started runs, so a record renamed in during a
# scan was never toasted, and a burst of changes hit the service's start
# limit, which stopped the path unit for the rest of the session. The kernel
# queues what lands during a scan; the first scan runs once the watch is up.
# While a toast is unsent, 30 quiet seconds rescan too.
toast_watch() {
  local line rc
  local -a retry
  exec 3< <(inotifywait -m -e moved_to -e close_write --format %f @systemDir@ 2>&1)
  while :; do
    retry=()
    [ "$unsent" = 0 ] || retry=(-t 30)
    rc=0
    IFS= read -r "${retry[@]}" line <&3 || rc=$?
    if [ "$rc" -gt 128 ]; then
      line=retry
    elif [ "$rc" -ne 0 ]; then
      break
    fi
    [ "$line" = "Setting up watches." ] || toast_new
  done
  echo "unit-failure: watch on @systemDir@ ended"
  return 1
}

case "${1:-}" in
  record) shift; [ "$#" -eq 3 ] || { echo "usage: unit-failure record system|user NAME SPEC" >&2; exit 64; }; record "$@" ;;
  toast-watch) toast_watch ;;
  *) echo "usage: unit-failure record system|user NAME SPEC | toast-watch" >&2; exit 64 ;;
esac
