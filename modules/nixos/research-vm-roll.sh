inst=${1:?instance}
case "$inst" in
  research-agent|scraper) ;;
  *) echo "research-vm-roll: unknown instance $inst" >&2; exit 2 ;;
esac

STATE=/var/lib/microvms/$inst
LOCK_DIR=@lockDir@
SLOTS=@slots@
MARKER=/run/research-agent/rolling
OWN=/run/research-vm-roll/$inst/marked
GCROOT=/nix/var/nix/gcroots/research-vm-$inst-booted-src
CUR_GCROOT=/nix/var/nix/gcroots/research-vm-$inst-current-src
NOTIFY=/run/microvm-healthcheck-notify/roll-$inst
QUIET=@quietSeconds@
READY_TIMEOUT=@readyTimeoutSeconds@
SLOT_WAIT=@slotWaitSeconds@
# One roll at a time: both instances share the slots (and this
# StateDirectory, root's, 0700, so root may create the file here).
ROLL_LOCK=/var/lib/research-vm-roll/roll.lock
# When a roll last gave the slots back, and how long the next one lets
# queued calls have them first (acquire_all).
RELEASED=/var/lib/research-vm-roll/released
HANDOFF_S=5
# Each command of the readiness probe, whole (ready()).
READY_PROBE_S=15
PENDING_NOTIFY_S=86400
# Rolls one run makes while `next` keeps moving, before it defers.
MAX_ROLLS=3
RESEARCH_VM_KEY=@hostKey@
HOST_PUB=/var/lib/research-agent/vm-ssh/ssh_host_ed25519_key.pub

log() { echo "research-vm-roll@$inst: $*"; }
notify() {
  log "NOTIFY: $*"
  date +%s > "$NOTIFY" 2>/dev/null || true
}

# ---- marker: /run/research-agent is jonathan's dir, so never write
# through a name there (a planted symlink would aim root's write).
# mktemp is O_EXCL, rename replaces a symlink rather than following
# it, unlink never follows.
# Invariant: the marker exists only while a live roll holds the roll
# lock. Only a roll holding it marks (every slot held, so the lock
# too) and unmarks; each removes a stale one as it takes the lock;
# ExecStopPost (unmarkScript) only while the lock is free.
LOCK_HELD=0
mark() {
  local tmp
  if tmp=$(mktemp /run/research-agent/.rolling.XXXXXX) && mv -fT "$tmp" "$MARKER"; then
    : > "$OWN"
  else
    rm -f "${tmp:-}"
    log "could not set $MARKER; the watchdog may count probes during the restart"
  fi
}
unmark() {
  if [ "$LOCK_HELD" = 1 ]; then rm -f "$MARKER" "$OWN"; fi
}

# ---- roll lock and slots
FDS=()
ROLL_FD=""
# The slots, then the roll lock: the next roll starts on free slots.
release_all() {
  local fd
  if [ "${#FDS[@]}" -gt 0 ]; then
    for fd in "${FDS[@]}"; do exec {fd}<&-; done
    FDS=()
    date +%s > "$RELEASED" 2>/dev/null || true
  fi
  if [ -n "$ROLL_FD" ]; then
    LOCK_HELD=0
    exec {ROLL_FD}<&-
    ROLL_FD=""
  fi
}
cleanup() { unmark; release_all; }
trap cleanup EXIT
trap 'exit 143' TERM INT

config_error() {
  notify "$1"
  exit 1
}

# open_slot <file>: open one of jonathan's slot files into SLOT_FD.
# Never create one: whoever creates it owns it, and the MCP's O_RDWR
# open of a root-owned 0600 file fails EACCES — every research call
# would fail. systemd-tmpfiles creates them owned by jonathan; a
# missing one is a configuration error.
SLOT_FD=""
open_slot() {
  local f=$1 real owner
  if [ -L "$f" ] || [ ! -f "$f" ]; then
    config_error "slot file $f is missing or not a regular file (systemd-tmpfiles creates it, owned by jonathan); not creating it as root"
  fi
  # O_RDONLY, no O_CREAT: flock needs no write access.
  exec {SLOT_FD}<"$f" || config_error "cannot open slot file $f"
  # Check what was actually opened, not the name: a swapped-in
  # symlink would have been followed by the open.
  real=$(readlink "/proc/$$/fd/$SLOT_FD")
  owner=$(stat -L -c %U "/proc/$$/fd/$SLOT_FD")
  if [ "$real" != "$f" ] || [ "$owner" != jonathan ]; then
    config_error "slot file $f resolves to $real owned by $owner; expected jonathan's own file"
  fi
}

# wait_slot <i>: block on slot i until DEADLINE; 1 past it.
DEADLINE=0
wait_slot() {
  local i=$1 left
  while :; do
    left=$(( DEADLINE - $(date +%s) ))
    if [ "$left" -le 0 ]; then
      log "slot $i still held by a run after ${SLOT_WAIT}s"
      return 1
    fi
    flock -x -w "$(( left < 60 ? left : 60 ))" "${FDS[$i]}" && return 0
    log "still waiting for slot $i"
  done
}

# The roll lock first: two rolls at once (one switch changes both
# guests) would take the slots in different orders, each holding one
# while it waits for the other's: no capacity for calls until a
# deadline, and a roll deferred. With it, the second roll waits
# holding no slot until the first has released.
# Then every slot, probe first: holding slots while a long run finishes
# would cut the capacity left to queued calls for the whole wait.
#   1. probe each slot (LOCK_NB); all free: hold them all;
#   2. one busy: give back what the probe took and block on that one
#      HOLDING NOTHING, so the other slots keep serving (N-1);
#   3. once it is won, keep it and take the rest in order, keeping
#      each one won while waiting for the next (a call may have taken
#      one during step 2; it is a short wait behind it).
# Bounded: one deadline, SLOT_WAIT s from the start, covers the roll
# lock and steps 2 and 3. Returns 1 past it (the caller gives the lock
# and every slot back and defers, DRAIN_WHY saying why), so queued
# calls never wait behind a long run AND the roll.
DRAIN_WHY=""
# got_lock: the roll lock is this roll's. A marker now is stale (the
# invariant above: no other roll is alive to own it).
got_lock() {
  LOCK_HELD=1
  rm -f "$MARKER" "$OWN"
}
acquire_all() {
  local i busy="" left released
  DEADLINE=$(( $(date +%s) + SLOT_WAIT ))
  DRAIN_WHY="a run held a slot for ${SLOT_WAIT}s"
  exec {ROLL_FD}>>"$ROLL_LOCK" || config_error "cannot open the roll lock $ROLL_LOCK"
  if ! flock -n -x "$ROLL_FD"; then
    log "waiting for the roll lock (another roll holds it; no slot taken)"
    while :; do
      left=$(( DEADLINE - $(date +%s) ))
      if [ "$left" -le 0 ]; then
        log "the roll lock still held by another roll after ${SLOT_WAIT}s"
        DRAIN_WHY="another roll held the roll lock for ${SLOT_WAIT}s"
        return 1
      fi
      flock -x -w "$(( left < 60 ? left : 60 ))" "$ROLL_FD" && break
      log "still waiting for the roll lock"
    done
  fi
  got_lock
  # Back-to-back drains (this run rolling again for a change that
  # landed during its roll, or the scraper roll's kick of the research
  # roll): the calls that queued behind the last roll go first. Their
  # FIFO head tries the slots every ~2 s (research-agent
  # _VM_LOCK_HEAD_POLL_SECS, jittered up to 2.5 s); probed at once, the
  # slots just freed are this roll's, and those calls wait out a
  # second roll's caps too, past the 1800 s ONE roll is bounded to
  # (the assertion below). Holding no slot; past the deadline, defer.
  released=$(tr -cd 0-9 2>/dev/null < "$RELEASED" || true)
  released=${released:-0}
  if [ $(( $(date +%s) - released )) -lt "$HANDOFF_S" ]; then
    log "the last roll released the slots under ${HANDOFF_S}s ago; queued calls take them first"
    while [ "$(date +%s)" -lt $(( released + HANDOFF_S )) ]; do
      if [ "$(date +%s)" -ge "$DEADLINE" ]; then DRAIN_WHY="the roll lock and the handoff took ${SLOT_WAIT}s"; return 1; fi; sleep 1
    done
  fi
  for ((i = 0; i < SLOTS; i++)); do
    open_slot "$LOCK_DIR/agent.lock.$i"
    FDS+=("$SLOT_FD")
  done
  for ((i = 0; i < SLOTS; i++)); do
    if ! flock -n -x "${FDS[$i]}"; then busy=$i; break; fi
  done
  if [ -n "$busy" ]; then
    for ((i = 0; i < busy; i++)); do flock -u "${FDS[$i]}"; done
    log "waiting for slot $busy (a run holds it; holding no slot meanwhile, the others keep serving)"
    wait_slot "$busy" || return 1
    log "holding slot $busy"
    for ((i = 0; i < SLOTS; i++)); do
      [ "$i" -eq "$busy" ] && continue
      if ! flock -n -x "${FDS[$i]}"; then
        log "waiting for slot $i (a run holds it; keeping the slots won)"
        wait_slot "$i" || return 1
      fi
      log "holding slot $i"
    done
    return 0
  fi
  for ((i = 0; i < SLOTS; i++)); do log "holding slot $i"; done
}

# ---- state probes
vm_state() { systemctl show -P ActiveState "microvm@$inst.service"; }
vm_substate() { systemctl show -P SubState "microvm@$inst.service"; }
link() { readlink "$STATE/$1" 2>/dev/null || echo none; }
health() { curl -fsS -m 5 http://127.0.0.1:8123/health 2>/dev/null; }

# The store path a runner's guest mounts as /workspace (the scraper's
# share is <src>/scraper), or nothing when it names none.
src_of() {
  local s
  s=$(cat "$1/share/microvm/virtiofs/workspace/source" 2>/dev/null || true)
  case "$s" in
    /nix/store/?*) printf '%s\n' "$s" | cut -d/ -f1-4 ;;
  esac
}

# pin <gcroot> <runner> <what>: a GC root for the source <runner>'s
# guest mounts. The runner records its `workspace` share source as
# text, with the store context dropped: once the profile has moved on
# and the old generations are collected, nothing else pins the
# source a runner that lags it (`current`, `booted`) still mounts.
pin() {
  local root=$1 runner=$2 src
  src=$(src_of "$runner")
  if [ -z "$src" ]; then
    log "$3 ($runner) names no store workspace source; $root left as is"
    return 0
  fi
  if [ "$(readlink "$root" 2>/dev/null || true)" != "$src" ]; then
    ln -sfnT "$src" "$root.tmp" && mv -fT "$root.tmp" "$root" \
      && log "GC root $root -> $src (what $3 mounts)"
  fi
}
pin_booted_src() { pin "$GCROOT" "$STATE/booted" "the booted guest"; }

# promote <runner>: `current` := <runner>, atomically, owned as
# microvm.nix's install-microvm leaves it. The only writer of
# `current` but the installer's first-install seed.
promote() {
  if [ "$(link current)" = "$1" ]; then return 0; fi
  pin "$CUR_GCROOT" "$1" "the approved runner"
  ln -sfnT "$1" "$STATE/.current.tmp"
  chown -h microvm:kvm "$STATE/.current.tmp"
  mv -fT "$STATE/.current.tmp" "$STATE/current"
  log "current -> $1 (approved)"
}

# Research VM: does the scraper already run the code <runner> would
# boot, and answer? Fail closed: a source that cannot be read is not
# reached. `booted` is set when the scraper STARTS, so a scraper roll
# that booted the code and then gave up unready leaves it naming the
# new code; its /health must say ok too.
GATE=""
scraper_reached() {
  local want have
  want=$(src_of "$1")
  have=$(src_of /var/lib/microvms/scraper/booted)
  if [ -z "$want" ]; then
    GATE="$1 names no store workspace source"
  elif [ -z "$have" ]; then
    GATE="the scraper's booted runner names no store workspace source"
  elif [ "$want" != "$have" ]; then
    GATE="the scraper still runs $have, not $want; the research VM rolls after it"
  elif ! health | jq -e '.status == "ok"' >/dev/null 2>&1; then
    GATE="the scraper runs $want but its /health is not ok; the research VM rolls after it is ready"
  else
    return 0
  fi
  return 1
}

# need [next]: 0 = roll (REASON says why; DOWN=1: the VM runs no
# guest, so approve without a start), 1 = nothing to do (logged),
# 2 = defer (DEFER_WHY). `next` as given (the value the roll read
# once), else read now.
REASON=""
DEFER_WHY=""
DOWN=0
need() {
  local st nxt cur bt
  DOWN=0
  st=$(vm_state)
  nxt=${1:-$(link next)}
  cur=$(link current)
  bt=$(link booted)
  if [ "$nxt" = none ]; then
    log "not needed: no $STATE/next (install-microvm-$inst has not run)"
    return 1
  fi
  case "$st" in
    active)
      if [ "$nxt" != "$cur" ]; then
        REASON="next $nxt != current $cur"
        return 0
      fi
      if [ "$bt" != "$cur" ]; then
        REASON="booted $bt != current $cur"
        return 0
      fi
      log "not needed: next == current == booted"
      return 1 ;;
    activating|deactivating|reloading|refreshing)
      # Between two of Restart='s attempts: no guest, and the next
      # attempt boots `current`.
      if [ "$st" = activating ] && [[ "$(vm_substate)" == auto-restart* ]]; then
        if [ "$nxt" != "$cur" ]; then
          DOWN=1
          REASON="next $nxt != current $cur; microvm@$inst runs no guest (between Restart= attempts)"
          return 0
        fi
        log "not needed: next == current, and microvm@$inst's next Restart= attempt boots it"
        return 1
      fi
      if [ "$nxt" != "$cur" ] || [ "$bt" != "$cur" ]; then
        DEFER_WHY="microvm@$inst is $st (started or stopped outside the roll)"
        return 2
      fi
      log "not needed: next == current, and microvm@$inst is $st"
      return 1 ;;
    failed)
      # Failed for good: no guest. Its watchdog restarts it, booting
      # `current`; a runner staged since is approved for that start.
      if [ "$nxt" != "$cur" ]; then
        DOWN=1
        REASON="next $nxt != current $cur; microvm@$inst runs no guest (failed)"
        return 0
      fi
      log "not needed: next == current, and microvm@$inst is failed (its watchdog restarts it)"
      return 1 ;;
    *)
      # Stopped, with a `current` that names no bootable runner (the
      # installer left the seed to this roll: the scraper did not run
      # that code yet): no start can boot anything, so approve `next` as
      # for a VM that runs no guest.
      if [ "$nxt" != "$cur" ] && [ ! -e "$STATE/current/bin/microvm-run" ]; then
        DOWN=1
        REASON="next $nxt != current $cur; current names no bootable runner, so microvm@$inst cannot start"
        return 0
      fi
      # Stopped: nothing to drain. Its next start boots `current`
      # (approved), and the path unit runs this after that start.
      log "not needed: microvm@$inst is $st (its next start boots current, and the roll follows)"
      return 1 ;;
  esac
}

# Scraper: may it restart now? 0 = roll, 1 = defer. Every slot is
# held, so no run can open a session meanwhile. Per probe:
#   idle    0 open sessions and 0 pending artifacts: roll at once;
#   busy    it reports work: past the cap, defer (its artifacts may
#           still be pulled; they expire after 1800 s, so a defer
#           loop ends by itself);
#   legacy  no counters (pre-broker scraper), or
#   bad     /health unreachable or its counters malformed: idleness
#           cannot be observed. If no probe in the whole cap said
#           busy, roll anyway: every slot held for the cap is the
#           same evidence the legacy case rests on, and a scraper
#           that cannot answer /health is broken, which the restart
#           may fix and deferring never will.
scraper_idle() {
  local start now verdict busy=""
  start=$(date +%s)
  while :; do
    verdict=bad
    if h=$(health); then
      verdict=$(jq -r '
        if (.open_sessions | type) == "number" and (.pending_artifacts | type) == "number" then
          (if .open_sessions == 0 and .pending_artifacts == 0 then "idle" else "busy \(.open_sessions) \(.pending_artifacts)" end)
        elif has("open_sessions") or has("pending_artifacts") then "bad"
        else "legacy" end' <<<"$h" 2>/dev/null || echo bad)
    fi
    now=$(date +%s)
    case "$verdict" in
      idle)
        log "scraper idle: 0 open sessions, 0 pending artifacts"
        return 0 ;;
      busy*) busy=$verdict ;;
    esac
    if [ $((now - start)) -ge "$QUIET" ]; then
      if [ -n "$busy" ]; then
        log "scraper not idle after ${QUIET}s ($busy); releasing every slot and deferring the roll"
        return 1
      fi
      if [ "$verdict" = legacy ]; then
        log "legacy scraper (no idle counters): every slot held for ${QUIET}s, treating as idle"
      else
        log "scraper idleness unobservable for ${QUIET}s (/health unreachable or malformed), never busy, every slot held: rolling anyway"
      fi
      return 0
    fi
    sleep 2
  done
}

# Every command bounded whole (READY_PROBE_S, then SIGKILL 2 s on):
# ssh's ConnectTimeout covers the connection and key exchange only, so
# a guest that accepts and then hangs in authentication or the session
# would hold every slot and the marker past READY_TIMEOUT. At most
# three commands, 51 s: inside the minute the assertion below keeps
# for the last probe and the restart job.
ready() {
  local h
  # While the restart job still runs (a stop that hangs past the
  # restart's timeout) the guest answering is the OLD one.
  [ "$(vm_state)" = active ] || return 1
  if [ "$inst" = research-agent ]; then
    timeout -k 2 "$READY_PROBE_S" ssh-keyscan -t ed25519 -p 2223 -T 10 127.0.0.1 2>/dev/null \
      | grep -q ' ssh-ed25519 ' || return 1
    local kh=/run/research-vm-roll/$inst/known_hosts
    if [ -r "$HOST_PUB" ]; then
      printf '[127.0.0.1]:2223 %s\n' "$(cut -d' ' -f1,2 "$HOST_PUB")" > "$kh"
    else
      timeout -k 2 "$READY_PROBE_S" ssh-keyscan -t ed25519 -p 2223 -T 10 127.0.0.1 2>/dev/null > "$kh" || return 1
    fi
    timeout -k 2 "$READY_PROBE_S" ssh -F /dev/null -i "$RESEARCH_VM_KEY" -p 2223 \
      -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=10 \
      -o StrictHostKeyChecking=yes -o UserKnownHostsFile="$kh" \
      agent@127.0.0.1 true </dev/null >/dev/null 2>&1
  else
    h=$(health) || return 1
    jq -e '.status == "ok"' <<<"$h" >/dev/null 2>&1 || return 1
  fi
}

# Give every slot and the marker back and fail the unit: the VM's own
# watchdog (which skips its probe only while a roll runs) then takes
# it over with its restart, cooldown and give-up logic. And arm the
# retry: a switch during this roll may have staged a runner it never
# looked at, and the installer's arming of the timer then fired into
# this run (a start of a running unit does nothing). need() decides
# then; without it that runner would wait for the next switch.
give_up() {
  unmark
  release_all
  notify "$1"
  systemctl restart "research-vm-roll-retry-$inst.timer" \
    || log "could not arm research-vm-roll-retry-$inst.timer; the next path trigger retries"
  exit 1
}

# roll <T>: promote T, restart once, wait until the VM runs T and
# answers, bounded by READY_TIMEOUT from the restart. Nothing else
# restarts the VM meanwhile (its watchdog skips while the marker is
# set); systemd's Restart= may retry a start (the unit activating).
roll() {
  local t=$1 deadline st
  promote "$t"
  log "all $SLOTS slots held; restarting microvm@$inst ($REASON)"
  deadline=$(( $(date +%s) + READY_TIMEOUT ))
  # try-restart: a unit stopped since need() stays stopped.
  timeout "$READY_TIMEOUT" systemctl try-restart "microvm@$inst.service" \
    || log "restart job did not finish cleanly; waiting for readiness anyway"
  until ready; do
    st=$(vm_state || true)
    case "$st" in
      inactive)
        unmark
        release_all
        log "microvm@$inst is inactive: stopped outside the roll; left stopped, every slot and the marker released (its next start boots current, $t)"
        exit 0 ;;
      failed)
        give_up "microvm@$inst failed to start $t; released every slot and the marker, its watchdog takes over" ;;
    esac
    if [ "$(date +%s)" -ge "$deadline" ]; then
      give_up "microvm@$inst not ready ${READY_TIMEOUT}s after a drained restart; released every slot and the marker, its watchdog takes over"
    fi
    sleep 5
  done
  if [ "$(link booted)" != "$t" ]; then
    give_up "microvm@$inst booted $(link booted), not the approved $t; released every slot and the marker"
  fi
  log "ready"
  pin_booted_src
  unmark
  release_all
  log "released"
}

# A roll is deferrable, a research call is not: callers wait up to
# 1800 s for a slot, exactly the scraper's artifact TTL, so holding
# every slot until a crashed run's artifacts expire (or until a long
# run frees its slot) would turn queued calls into "research backend
# busy" errors. The slot wait (slotWaitSeconds) and the scraper's idle
# wait (scraperQuietSeconds) are therefore capped; past either, every
# slot is released and the roll ends, to be retried by the retry
# timer (or the next path trigger). Pending for over 24 h across such
# retries notifies once.
PENDING_SINCE=/var/lib/research-vm-roll/$inst.pending-since
PENDING_NOTIFIED=/var/lib/research-vm-roll/$inst.pending-notified
defer() {
  unmark
  release_all
  local since
  [ -s "$PENDING_SINCE" ] || date +%s > "$PENDING_SINCE"
  since=$(cat "$PENDING_SINCE" 2>/dev/null || date +%s)
  if [ ! -e "$PENDING_NOTIFIED" ] && [ $(( $(date +%s) - since )) -ge "$PENDING_NOTIFY_S" ]; then
    notify "roll of microvm@$inst pending for over 24 h; latest deferral: $1"
    : > "$PENDING_NOTIFIED"
  fi
  systemctl restart "research-vm-roll-retry-$inst.timer" \
    || log "could not arm research-vm-roll-retry-$inst.timer; the next path trigger retries"
  log "deferred; every slot released; retrying in ${QUIET}s ($1)"
  exit 0
}

pin_booted_src
# What `current` mounts too: a stopped VM has no `booted`, and its next
# start boots `current`, which the installer may have kept or seeded.
pin "$CUR_GCROOT" "$STATE/current" "the approved runner"
rolls=0
while :; do
  rc=0; need || rc=$?
  [ "$rc" = 1 ] && break
  [ "$rc" = 2 ] && defer "$DEFER_WHY"
  if [ "$rolls" -ge "$MAX_ROLLS" ]; then
    defer "next moved during $MAX_ROLLS consecutive rolls"
  fi
  rolls=$((rolls + 1))
  log "roll needed: $REASON"
  # Before the drain: no slot taken for a roll that cannot happen.
  if [ "$inst" = research-agent ] && ! scraper_reached "$(link next)"; then defer "$GATE"; fi
  if ! acquire_all; then defer "$DRAIN_WHY"; fi
  # Marked from here, while every slot is held: queued calls extend
  # their wait over the scraper's quiet wait too (research-agent
  # mcp_server/server.py, _ROLL_MARKER_PATH), not only the restart.
  mark
  # A scraper that runs no guest has no session to wait for; one that
  # came up since need() said so waits below.
  quiet=0
  if [ "$inst" = scraper ] && [ "$DOWN" = 0 ]; then
    scraper_idle || defer "the scraper reported work for ${QUIET}s"
    quiet=1
  fi
  # What this roll boots is decided now, once, with every slot held.
  # Still running and still behind? An operator's stop meanwhile is
  # left alone (need() logs why).
  T=$(link next)
  rc=0; need "$T" || rc=$?
  if [ "$rc" = 1 ]; then
    unmark
    release_all
    break
  fi
  [ "$rc" = 2 ] && defer "$DEFER_WHY"
  if [ "$inst" = scraper ] && [ "$DOWN" = 0 ] && [ "$quiet" = 0 ] && ! scraper_idle; then
    defer "the scraper reported work for ${QUIET}s"
  fi
  if [ "$inst" = research-agent ] && ! scraper_reached "$T"; then defer "$GATE"; fi
  if [ "$DOWN" = 1 ]; then
    promote "$T"
    unmark
    release_all
    log "microvm@$inst runs no guest; $T approved without a start: its next start (Restart=, its watchdog, an operator) boots it"
    # Stopped because its last start found no bootable runner (a start
    # the switch or the host boot made): that start, now it can boot.
    # A stop of a running VM (the condition passed) stays a stop. The
    # start re-links `booted`, and the path unit runs the roll after it.
    if [ "$(vm_state)" = inactive ] && [ "$(systemctl show -P ConditionResult "microvm@$inst.service")" = no ]; then
      log "microvm@$inst's last start was refused for want of a bootable runner; starting it on $T"
      systemctl start --no-block "microvm@$inst.service" || log "could not start microvm@$inst"
      break
    fi
    continue
  fi
  roll "$T"
  # A switch during the roll staged a newer `next`: need() again.
done
rm -f "$PENDING_SINCE" "$PENDING_NOTIFIED"
# The scraper now runs what it will run: a research VM roll deferred
# on it (see scraper_reached) goes now, not at its next retry.
if [ "$inst" = scraper ]; then
  systemctl start --no-block research-vm-roll@research-agent.service \
    || log "could not start research-vm-roll@research-agent; its retry timer or next trigger runs it"
fi
