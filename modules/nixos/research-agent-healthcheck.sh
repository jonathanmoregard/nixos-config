set -u

STATE_DIR=/run/research-agent-healthcheck
COUNT_FILE="$STATE_DIR/fail-count"
LAST_RESTART_FILE="$STATE_DIR/last-restart-epoch"
BURST_FILE="$STATE_DIR/restart-burst-count"
GAVEUP_FILE="$STATE_DIR/gave-up"
NOTIFY_FILE=/run/microvm-healthcheck-notify/research-agent
THRESHOLD=3
# Consecutive watchdog restarts without a healthy probe before giving up: if
# two restarts did not fix it, a third will not.
GIVEUP_AFTER=2
# Re-touch the notify flag this often while given up. PathChanged only fires
# while a user session watches, so a give-up latched on an unattended boot
# would otherwise notify nobody.
RENOTIFY_S=3600
# A restart that did not help will not help 60 s later either. State lives in
# /run, wiped on host reboot; moving it to /var/lib needs a max-age check, or a
# stale last-restart epoch would gate out a legitimate restart.
COOLDOWN_S=300

mkdir -p "$STATE_DIR"

# Non-negative integer from a state file; missing or corrupt reads as 0. Under
# `set -u`, arithmetic on a non-numeric value aborts the script, so one bad
# byte on disk would stop the watchdog for good.
read_int() {
  local v
  v=$(cat "$1" 2>/dev/null | tr -cd '0-9' | head -c 12)
  [ -z "$v" ] && v=0
  printf '%s' "$v"
}

# Copies the guest console from the host journal to /var/lib (newest 20 kept),
# so a wedge stays on record after journald rotates it. Best-effort: a failed
# snapshot must never block the recovery restart. The scraper healthcheck has
# no equivalent: the warm-reboot wedge this diagnoses is only seen here.
WEDGE_LOG_DIR=/var/lib/research-agent/wedge-logs
snapshot_console() {
  local reason="$1" ts f
  ts=$(date +%Y%m%dT%H%M%S 2>/dev/null) || return 0
  mkdir -p "$WEDGE_LOG_DIR" 2>/dev/null || return 0
  f="$WEDGE_LOG_DIR/wedge-$ts.log"
  {
    echo "# research-agent microvm wedge snapshot"
    echo "# captured: $(date -Iseconds 2>/dev/null)"
    echo "# reason: $reason"
    echo "# ---- last 10 min of microvm@research-agent.service (guest console) ----"
    # timeout: a wedged guest can slow journald, and the dump must fit the
    # oneshot's 30 s budget. -n 5000 bounds each file.
    timeout --kill-after=2 10 \
      journalctl -u microvm@research-agent.service \
        --since "-10min" -n 5000 --no-pager 2>/dev/null || true
  } > "$f" 2>/dev/null || return 0
  echo "healthcheck: wrote wedge snapshot $f"
  ls -1t "$WEDGE_LOG_DIR"/wedge-*.log 2>/dev/null | tail -n +21 | while IFS= read -r old; do
    rm -f "$old" 2>/dev/null || true
  done
  return 0
}

# Restart the VM unless the burst budget is spent; $1 is the journal line.
# Past GIVEUP_AFTER, latch gave-up, notify once through the flag file (a
# PathChanged user unit runs notify-send), and stop restarting until an
# operator or a fixed deploy brings sshd back.
restart_or_give_up() {
  local why="$1" now burst
  now=$(date +%s)
  burst=$(read_int "$BURST_FILE")
  if [ "$burst" -ge "$GIVEUP_AFTER" ]; then
    # tmpfiles creates it, but not necessarily before the first run on a fresh
    # boot.
    mkdir -p "${NOTIFY_FILE%/*}" 2>/dev/null || true
    if [ ! -e "$GAVEUP_FILE" ]; then
      : > "$GAVEUP_FILE"
      date +%s > "$NOTIFY_FILE" || true
      snapshot_console "give-up: $burst restarts without recovery"
      echo "healthcheck: GIVING UP after $burst restarts without recovery; not restarting again. Inspect: journalctl -u microvm@research-agent.service and $WEDGE_LOG_DIR; recover: systemctl restart microvm@research-agent.service"
    else
      # NOTIFY_FILE holds the last notification's epoch; re-touch it when stale
      # so a session that starts later still hears about the outage.
      last_notify=$(read_int "$NOTIFY_FILE")
      if [ $((now - last_notify)) -ge "$RENOTIFY_S" ]; then
        date +%s > "$NOTIFY_FILE" || true
      fi
      echo "healthcheck: given up ($burst restarts without recovery); awaiting operator"
    fi
    exit 0
  fi
  echo "$why"
  echo "$now" > "$LAST_RESTART_FILE"
  echo 0 > "$COUNT_FILE"
  echo $((burst + 1)) > "$BURST_FILE"
  # Restart first, with --no-block: it returns once the job is queued, so
  # recovery happens even if the snapshot hangs past the 30 s budget, and the
  # 1-min timer keeps its cadence. The guest console is in the host journal,
  # which the restart does not erase.
  systemctl restart --no-block microvm@research-agent.service
  snapshot_console "$why"
  exit 0
}

# active: probe sshd. failed: systemd gave up retrying, so restart subject to
# cooldown. inactive: an operator stopped it; leave it. activating and
# deactivating: systemd's own timeouts handle a stuck job.
state=$(systemctl is-active microvm@research-agent.service 2>/dev/null || true)
case "$state" in
  active) ;;
  failed)
    now=$(date +%s)
    last=$(read_int "$LAST_RESTART_FILE")
    since_last=$((now - last))
    if [ "$since_last" -lt "$COOLDOWN_S" ]; then
      echo "healthcheck: unit failed but cooldown active (${since_last}s < ${COOLDOWN_S}s); not restarting"
      exit 0
    fi
    restart_or_give_up "healthcheck: unit is failed; restarting (cooldown elapsed)"
    ;;
  *)
    exit 0
    ;;
esac

count=$(read_int "$COUNT_FILE")

# Banner exchange only: no auth, no known_hosts change; any key line means sshd
# is alive. -T 10: a busy but healthy VM can miss 5 s. -t names only the guest's
# own host key types (keyscanTypes); probing rsa and ecdsa, which it does not
# serve, hangs until -T and fails the probe.
if ssh-keyscan -t @keyscanTypes@ -p 2223 -T 10 127.0.0.1 2>/dev/null | grep -q '^[^#]'; then
  if [ "$count" -gt 0 ]; then
    echo "healthcheck: recovered after $count consecutive failures"
  fi
  if [ -e "$GAVEUP_FILE" ] || [ "$(read_int "$BURST_FILE")" -gt 0 ]; then
    echo "healthcheck: VM healthy; clearing restart-burst/give-up state"
    rm -f "$GAVEUP_FILE"
    echo 0 > "$BURST_FILE"
  fi
  echo 0 > "$COUNT_FILE"
  exit 0
fi

# Probe failed. If the host itself is offline, a VM restart cannot help and
# would spend the give-up budget on a false alarm: don't count or restart, and
# reset the streak. DNS alone lies behind captive portals, so a TCP handshake to
# :443 is required too. --kill-after: glibc NSS lookups can ignore SIGTERM.
host_online() {
  timeout --kill-after=2 5 getent ahostsv4 api.anthropic.com >/dev/null 2>&1 \
    || return 1
  timeout --kill-after=2 5 bash -c 'exec 3<>/dev/tcp/api.anthropic.com/443' 2>/dev/null \
    || return 1
  return 0
}
if ! host_online; then
  echo "healthcheck: probe failed but host is offline; not counting"
  echo 0 > "$COUNT_FILE"
  exit 0
fi

# Busy gate: the research-agent MCP touches ACTIVITY_FILE every ~20 s while a
# call's ssh runs, and a live run can load the guest enough to delay the probe.
# A fresh heartbeat means busy, not dead: don't count, don't restart. The MCP
# clears the file on exit and heartbeats only around the live call, so a dead VM
# or a crashed MCP goes stale within ACTIVITY_FRESH_S.
ACTIVITY_FILE=/run/research-agent/active
ACTIVITY_FRESH_S=90
if [ -e "$ACTIVITY_FILE" ]; then
  now=$(date +%s)
  hb=$(stat -c %Y "$ACTIVITY_FILE" 2>/dev/null | tr -cd '0-9')
  [ -z "$hb" ] && hb=0
  age=$((now - hb))
  if [ "$age" -lt "$ACTIVITY_FRESH_S" ]; then
    echo "healthcheck: probe failed but a research call is active (heartbeat ${age}s old); not counting"
    echo 0 > "$COUNT_FILE"
    exit 0
  fi
fi

count=$((count + 1))
echo "$count" > "$COUNT_FILE"
echo "healthcheck: probe failed ($count/$THRESHOLD)"

if [ "$count" -lt "$THRESHOLD" ]; then
  exit 0
fi

now=$(date +%s)
last=$(read_int "$LAST_RESTART_FILE")
since_last=$((now - last))
if [ "$since_last" -lt "$COOLDOWN_S" ]; then
  echo "healthcheck: threshold hit but cooldown active (${since_last}s < ${COOLDOWN_S}s); not restarting"
  exit 0
fi

restart_or_give_up "healthcheck: restarting microvm@research-agent.service after $count consecutive failures"
