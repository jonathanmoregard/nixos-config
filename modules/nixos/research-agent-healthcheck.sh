set -u

STATE_DIR=/run/research-agent-healthcheck
COUNT_FILE="$STATE_DIR/fail-count"
LAST_RESTART_FILE="$STATE_DIR/last-restart-epoch"
BURST_FILE="$STATE_DIR/restart-burst-count"
GAVEUP_FILE="$STATE_DIR/gave-up"
NOTIFY_FILE=/run/microvm-healthcheck-notify/research-agent
THRESHOLD=3
# Consecutive watchdog restarts with no healthy probe in between
# before giving up. 2 = "a restart didn't fix it, and neither did
# the restart after that" — at that point the failure is
# persistent and restart #3 won't differ.
GIVEUP_AFTER=2
# Re-touch the notify flag this often while given up. PathChanged
# only sees writes that happen while a user session is watching —
# a give-up latched on an unattended boot would otherwise notify
# into the void once and never again. Hourly = at most one
# notification per hour of ongoing outage, no per-minute spam.
RENOTIFY_S=3600
# 5-min cooldown: a real fix takes one restart; if a restart
# didn't help, restarting again 60s later won't either, and
# tight-looping restarts on a deeply broken VM just burns disk
# and clutters the journal. Operator gets visible breathing room
# to look.
#
# State lives in /run (tmpfs) — wiped on host reboot. That's
# intentional: host boot is itself a much longer cooldown than
# 5min and the new microvm comes up fresh, so any pre-reboot
# restart history is meaningless. Don't move to /var/lib without
# also adding a max-age check, or a stale last-restart-epoch from
# days ago will gate out a legitimate restart.
COOLDOWN_S=300

mkdir -p "$STATE_DIR"

# Read a non-negative integer from a state file. Strips
# everything except digits and clamps to 12 chars (comfortably
# covers unix epochs through year 33658 and any plausible
# fail-count). Empty / non-existent / corrupted input → 0.
# Under `set -u`, an unsanitized `count=$((count+1))` on
# non-numeric input aborts the script with "unbound variable"
# or "syntax error" and bricks the watchdog forever — one bad
# byte on disk = no more restarts. This guard makes that
# impossible.
read_int() {
  local v
  v=$(cat "$1" 2>/dev/null | tr -cd '0-9' | head -c 12)
  [ -z "$v" ] && v=0
  printf '%s' "$v"
}

# Capture the guest serial console the instant a wedge is detected,
# BEFORE the restart destroys the wedged qemu. The guest console is
# streamed to the journal via qemu's stdio chardev, so this is the
# only window in which the warm-reboot failure (second-boot PCI
# enumeration → /dev/disk/by-label/nix-store never materializes →
# emergency shell) is still on record — journald may later rotate it
# out. Written to /var/lib (survives host reboot) and pruned to the
# newest 20 so it can't grow unbounded. Best-effort: a failure to
# snapshot must never block the recovery restart, so every step
# swallows errors and returns 0. This is diagnostic instrumentation
# for the unreproduced 2026-07 warm-reboot wedge.
#
# TWIN DIVERGENCE (intentional): the scraper healthcheck has NO
# equivalent — the warm-reboot wedge has only been observed on
# research-agent. Don't "sync the twins" by copying this over
# without an observed scraper wedge to diagnose.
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
    # timeout: a wedged guest can pin a host core and make journald
    # slow; the dump must never eat the oneshot's 30s budget. -n 5000
    # bounds the file so a boot-looping guest can't write MBs ×20.
    timeout --kill-after=2 10 \
      journalctl -u microvm@research-agent.service \
        --since "-10min" -n 5000 --no-pager 2>/dev/null || true
  } > "$f" 2>/dev/null || return 0
  echo "healthcheck: wrote wedge snapshot $f"
  # Keep only the newest 20 snapshots.
  ls -1t "$WEDGE_LOG_DIR"/wedge-*.log 2>/dev/null | tail -n +21 | while IFS= read -r old; do
    rm -f "$old" 2>/dev/null || true
  done
  return 0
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
  roll_state=$(systemctl show -P ActiveState research-vm-roll@research-agent.service 2>/dev/null || true)
  [ "$roll_state" = active ] || [ "$roll_state" = activating ] || return 0
  flock -n /run/research-vm-roll/research-agent.lock true 2>/dev/null && return 0
  echo "healthcheck: drained roll in progress (research-vm-roll@research-agent); $1"
  echo 0 > "$COUNT_FILE"
  exit 0
}

# Restart the VM unless the burst budget is exhausted. $1 is the
# journal line explaining why. Burst counts consecutive watchdog
# restarts with no healthy probe in between; a successful probe
# resets it. Past GIVEUP_AFTER, latch gave-up, fire the desktop
# notification once (flag-file write; PathChanged user unit sends
# the actual notify-send), and stop restarting until an operator
# or a fixed deploy brings sshd back.
restart_or_give_up() {
  local why="$1" now burst
  stand_down_for_roll "not restarting"
  now=$(date +%s)
  burst=$(read_int "$BURST_FILE")
  if [ "$burst" -ge "$GIVEUP_AFTER" ]; then
    # tmpfiles creates this dir, but don't depend on ordering on a
    # fresh boot — a lost mkdir here means a lost notification.
    mkdir -p "${NOTIFY_FILE%/*}" 2>/dev/null || true
    if [ ! -e "$GAVEUP_FILE" ]; then
      : > "$GAVEUP_FILE"
      date +%s > "$NOTIFY_FILE" || true
      snapshot_console "give-up: $burst restarts without recovery"
      echo "healthcheck: GIVING UP after $burst restarts without recovery; not restarting again. Inspect: journalctl -u microvm@research-agent.service and $WEDGE_LOG_DIR; recover: systemctl restart microvm@research-agent.service"
    else
      # NOTIFY_FILE holds the epoch of the last notification —
      # re-touch when stale so a session that appears after the
      # latch still hears about the outage.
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
  # Queue the recovery restart FIRST — --no-block returns as soon as
  # the job is enqueued, so recovery is guaranteed even if the
  # snapshot below hangs and systemd SIGTERMs this oneshot at its 30s
  # budget. The guest console lives in the HOST journal, which the
  # qemu restart does not erase, so snapshotting after the restart
  # loses no evidence while removing any risk of blocking recovery.
  # The restart boots `current`, the runner the last drained roll approved
  # (research-vm-roll.nix), never one a switch merely staged (`next`).
  systemctl restart --no-block microvm@research-agent.service
  snapshot_console "$why"
  exit 0
}

# The microvm unit can be in one of several states; only some
# warrant attention from the watchdog:
#   active      → probe sshd; restart if persistently dead
#   failed      → systemd has given up retrying (Restart=always
#                 exhausted); we are the recovery path. Treat
#                 like a probe-failure cycle: restart subject
#                 to cooldown.
#   inactive    → operator stopped it (or install-microvm
#                 hasn't run yet) — not our problem, exit 0
#                 silently to avoid fighting an admin action.
#   activating  → boot in progress; systemd's own
#                 TimeoutStartSec handles a stuck activation.
#   deactivating→ stop in progress; ditto.
# Drained roll in progress (research-vm-roll.nix): the research-agent is being
# restarted on purpose, every research slot is held, nothing is
# dialling it. Like a fresh heartbeat: skip the probe, no strike.
# Only while that roll unit is actually running (stand_down_for_roll).
# BEFORE the state switch: while the roll runs, a unit
# its restart left `failed` is the roll's to report (it releases every
# slot and exits at once, and this watchdog recovers the VM from its
# next tick), and the `failed` arm below would otherwise restart it
# while the roll still holds every slot.
stand_down_for_roll "not probing"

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

# ssh-keyscan does the protocol banner exchange only — no auth,
# no known_hosts mutation (-T sets the connect timeout). Piping
# to grep ensures we got a real key line, not just an empty
# response. The exact key value is uninteresting; presence is
# the signal that sshd is alive.
# -T 10 (was 5): the scraper twin's probe showed intermittent
# false negatives on a healthy-but-busy VM at -T 5, each costing
# a spurious restart of a warm guest. Banner exchange is cheap;
# the bigger budget only delays detection of a truly dead VM by
# seconds. Still well inside the unit's TimeoutStartSec=30s.
# -t is derived from the guest's own hostKeys (see keyscanTypes at
# the top of this file): without it, keyscan also probes rsa and
# ecdsa, which this guest does not serve, and those attempts hang
# until -T and fail the whole probe ~40% of the time.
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

# Probe failed. If the HOST itself can't resolve, we're offline.
# (Until 2026-10 the guest's egress-init held sshd back until
# connectivity returned; see the header for why this gate is now
# only precautionary.) A VM restart cannot help and would
# burn the give-up budget on a false alarm (2026-07-07 incident:
# offline boot → 26 failed probes → 2 futile restarts → give-up
# latch + CRITICAL "VM DOWN" while the only real problem was no
# WiFi). Don't count, don't restart; reset the streak so
# post-reconnect failures need three fresh strikes.
# Two-stage beacon: DNS alone lies behind captive portals (the
# portal resolves every name to itself), which would re-arm the
# restart/give-up path in exactly the offline situation this gate
# exists for. Demand a real TCP handshake to :443 as well.
# --kill-after: glibc NSS lookups can shrug off SIGTERM while
# blocked in the resolver; force SIGKILL so a hung resolver can't
# eat the oneshot's 30s budget.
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

# Busy gate: a research call actively dialing the VM keeps its
# heartbeat file fresh (the research-agent MCP touches
# /run/research-agent/active every ~20s while its ssh subprocess
# runs). A slow/unanswered ssh-keyscan DURING a live agent run is
# expected — a single research run loads the 3 GiB guest enough to
# delay the probe — NOT a dead VM. Restarting here would kill the
# in-flight call (2026-07-30: 93 mid-run restarts / 55 rc=255
# research failures in two days). Honor a FRESH heartbeat like the
# offline gate: don't count, don't restart. Staleness-bounded: the
# MCP clears the file on call-exit and only heartbeats around the
# live ssh call (not its own reconnect wait), so a genuinely dead VM
# or a crashed MCP goes stale within ACTIVITY_FRESH_S and normal
# recovery resumes — a dead VM is never masked longer than that.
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

# --no-block returns immediately after queuing the restart job
# instead of waiting for activation. Two reasons:
#   1. The oneshot stays short (a few seconds), which keeps the
#      1-min timer cadence intact. A blocking restart that takes
#      90s would suppress the next timer tick and let stuck
#      activations pile up as queued probe jobs.
#   2. The next timer tick observes whatever state the unit has
#      reached — `activating` no-ops silently, `active` probes
#      sshd, `failed` re-enters the failed-state branch above.
#      No need to block here just to confirm what the next probe
#      will see anyway.
restart_or_give_up "healthcheck: restarting microvm@research-agent.service after $count consecutive failures"
