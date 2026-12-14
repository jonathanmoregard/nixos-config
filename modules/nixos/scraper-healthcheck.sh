set -u

STATE_DIR=/run/scraper-healthcheck
COUNT_FILE="$STATE_DIR/fail-count"
LAST_RESTART_FILE="$STATE_DIR/last-restart-epoch"
BURST_FILE="$STATE_DIR/restart-burst-count"
GAVEUP_FILE="$STATE_DIR/gave-up"
NOTIFY_FILE=/run/microvm-healthcheck-notify/scraper
THRESHOLD=3
# Consecutive watchdog restarts with no healthy probe in between
# before giving up — see research-agent twin for rationale.
GIVEUP_AFTER=2
# Hourly notify re-touch while given up — see research-agent twin.
RENOTIFY_S=3600
# 5-min cooldown — same rationale as research-agent watchdog:
# tight-looping restarts on a deeply broken VM burns disk and
# clutters the journal; operator gets visible breathing room.
COOLDOWN_S=300

mkdir -p "$STATE_DIR"

# Read a non-negative integer from a state file. Strips everything
# except digits and clamps to 12 chars. Empty / non-existent /
# corrupted input → 0. Under `set -u`, unsanitized arithmetic on
# non-numeric input aborts the script and bricks the watchdog —
# one bad byte on disk = no more restarts. This guard makes that
# impossible. Mirrors the read_int in research-agent-microvm-healthcheck.nix.
read_int() {
  local v
  v=$(cat "$1" 2>/dev/null | tr -cd '0-9' | head -c 12)
  [ -z "$v" ] && v=0
  printf '%s' "$v"
}

# A drained roll of this VM in progress: exit, no strike (see the call
# before the state switch below). Checked there AND again where a restart
# is queued: a tick that passed the first check just before the roll took
# its lock probes the VM the roll is restarting, and the strike that probe
# adds must not turn into a competing restart. In progress: the roll unit
# runs AND its VM lock is busy (research-vm-roll.sh, VM_LOCK). A busy lock
# alone is not enough: the file is readable, so any process may hold it.
stand_down_for_roll() {
  local roll_state
  roll_state=$(systemctl show -P ActiveState research-vm-roll@scraper.service 2>/dev/null || true)
  [ "$roll_state" = active ] || [ "$roll_state" = activating ] || return 0
  flock -n /run/research-vm-roll/scraper.lock true 2>/dev/null && return 0
  echo "healthcheck: drained roll in progress (research-vm-roll@scraper); $1"
  echo 0 > "$COUNT_FILE"
  exit 0
}

# Restart the VM unless the burst budget is exhausted — mirrors
# the research-agent twin; see that file for full rationale.
restart_or_give_up() {
  local why="$1" now burst
  stand_down_for_roll "not restarting"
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

# State machine — same shape as research-agent watchdog. Only
# 'active' / 'failed' warrant attention; 'inactive' is operator
# action (silently exit), 'activating' / 'deactivating' are
# transient and systemd's own timeouts handle them.
# Drained roll in progress (research-vm-roll.nix): the scraper is being
# restarted on purpose, every research slot is held, nothing is
# dialling it. Like a fresh heartbeat: skip the probe, no strike.
# Only while that roll unit is actually running (stand_down_for_roll).
# BEFORE the state switch: while the roll runs, a unit
# its restart left `failed` is the roll's to report (it releases every
# slot and exits at once, and this watchdog recovers the VM from its
# next tick), and the `failed` arm below would otherwise restart it
# while the roll still holds every slot.
stand_down_for_roll "not probing"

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

# ssh-keyscan does the protocol banner exchange only — no auth,
# no known_hosts mutation. -T sets the connect timeout. Piping to
# grep ensures we got a real key line, not just an empty response.
# -T 10 (was 5): journal 2026-06-05 shows this probe flapping on a
# healthy-but-busy VM (probe failed 1/3 → recovered, repeatedly),
# killing a warm guest every ~15min once 3 misses lined up. The
# scraper renders JS with chromium on 2 vcpus — banner latency
# spikes past 5s under load are routine, not a liveness signal.
# And its API: /health (no bearer) answering status ok, the drained
# roll's readiness for this VM (research-vm-roll.sh, ready()). A roll that
# gives up on it hands the VM to this watchdog, so a guest whose sshd
# answers while its API does not must count here too.
if ssh-keyscan -t @keyscanTypes@ -p 2225 -T 10 127.0.0.1 2>/dev/null | grep -q '^[^#]' \
  && curl -fsS -m 10 http://127.0.0.1:8123/health 2>/dev/null | jq -e '.status == "ok"' >/dev/null 2>&1; then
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
