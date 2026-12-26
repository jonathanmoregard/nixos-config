set -u

STATE_DIR=/run/scraper-healthcheck
COUNT_FILE="$STATE_DIR/fail-count"
LAST_RESTART_FILE="$STATE_DIR/last-restart-epoch"
BURST_FILE="$STATE_DIR/restart-burst-count"
GAVEUP_FILE="$STATE_DIR/gave-up"
NOTIFY_FILE=/run/microvm-healthcheck-notify/scraper
THRESHOLD=3
# Consecutive watchdog restarts without a healthy probe before giving up.
GIVEUP_AFTER=2
# Re-touch the notify flag this often while given up;
# research-agent-healthcheck.sh says why.
RENOTIFY_S=3600
COOLDOWN_S=300

mkdir -p "$STATE_DIR"

# Non-negative integer from a state file; missing or corrupt reads as 0,
# because under `set -u` arithmetic on garbage would stop the watchdog for good.
read_int() {
  local v
  v=$(cat "$1" 2>/dev/null | tr -cd '0-9' | head -c 12)
  [ -z "$v" ] && v=0
  printf '%s' "$v"
}

# Restart unless the burst budget is spent, as in research-agent-healthcheck.sh.
restart_or_give_up() {
  local why="$1" now burst
  now=$(date +%s)
  burst=$(read_int "$BURST_FILE")
  if [ "$burst" -ge "$GIVEUP_AFTER" ]; then
    mkdir -p "${NOTIFY_FILE%/*}" 2>/dev/null || true
    if [ ! -e "$GAVEUP_FILE" ]; then
      : > "$GAVEUP_FILE"
      date +%s > "$NOTIFY_FILE" || true
      echo "healthcheck: GIVING UP after $burst restarts without recovery; not restarting again. Inspect: journalctl -u microvm@scraper.service; recover: systemctl restart microvm@scraper.service"
    else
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
  systemctl restart --no-block microvm@scraper.service
  exit 0
}

# 'inactive' is an operator's stop and is left alone; systemd's own timeouts
# handle 'activating' and 'deactivating'.
state=$(systemctl is-active microvm@scraper.service 2>/dev/null || true)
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

# Banner exchange only; any key line means sshd is alive. -T 10: chromium on
# 2 vCPUs routinely delays the banner past 5 s on a healthy VM.
if ssh-keyscan -t @keyscanTypes@ -p 2225 -T 10 127.0.0.1 2>/dev/null | grep -q '^[^#]'; then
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

restart_or_give_up "healthcheck: restarting microvm@scraper.service after $count consecutive failures"
