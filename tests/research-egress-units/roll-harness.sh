# The GENERATED research-vm-roll script (the unit's own ExecStart), run
# against a private file tree with systemctl, curl, ssh-keyscan, ssh and
# sleep stubbed; and the research-agent watchdog script beside it. Time is
# real; the timings are shrunk by rewriting their assignments in a copy.
#
# Inputs (env): roll (the generated script), healthcheck (the watchdog's
# filled script text).
set -uo pipefail

fail() {
  echo "FAIL: $*"
  for f in "${W:-/nonexistent}"/{out.log,calls.log,hc.log}; do
    [ -f "$f" ] && { echo "=== $f ==="; cat "$f"; }
  done
  exit 1
}

REALSLEEP=$(command -v sleep)
BASH_BIN=$(command -v bash)
OWNER=$(id -un)

# rewrite <src> <dst> <fs>: the production paths moved under <fs>. Refuses
# to run a copy that still names a production path (a pattern that stopped
# matching would otherwise aim the harness at the host's real files).
rewrite() {
  local src=$1 dst=$2 fs=$3
  sed -e "s|/var/lib/microvms|$fs/var/lib/microvms|g" \
      -e "s|/home/jonathan/.cache/research-agent|$fs/lock|g" \
      -e "s|/run/research-agent/|$fs/run/research-agent/|g" \
      -e "s|/run/research-agent-healthcheck|$fs/run/hc|g" \
      -e "s|/run/research-vm-roll/|$fs/run/research-vm-roll/|g" \
      -e "s|/run/microvm-healthcheck-notify/|$fs/run/notify/|g" \
      -e "s|/nix/var/nix/gcroots/|$fs/gcroots/|g" \
      -e "s|/var/lib/research-vm-roll/|$fs/var/lib/research-vm-roll/|g" \
      -e "s|/var/lib/research-agent/|$fs/var/lib/research-agent/|g" \
      "$src" > "$dst"
  if grep -nE '(^|[^a-z])/(var/lib/microvms|run/research-agent|home/jonathan|nix/var/nix/gcroots|run/microvm-healthcheck-notify|var/lib/research-vm-roll|run/research-vm-roll|var/lib/research-agent)' "$dst" \
      | grep -vE '^[0-9]+: *#'; then
    fail "$src: production path left after the rewrite (above)"
  fi
}

# set_var <file> <NAME> <value>: rewrite the one `NAME=...` line.
set_var() {
  [ "$(grep -c "^ *$2=" "$1")" = 1 ] || fail "expected exactly one '$2=' line in the roll script"
  sed -i "s|^\( *\)$2=.*|\1$2=$3|" "$1"
}

NEW=/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-research-agent-src
OLD=/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-research-agent-src

# source_file <runner dir> <text>: the runner's workspace share source.
source_file() {
  mkdir -p "$1/share/microvm/virtiofs/workspace"
  printf '%s\n' "$2" > "$1/share/microvm/virtiofs/workspace/source"
}

# scraper_at <text>|none: what the scraper's booted runner names (research VM
# workspaces only); `none` is a runner that names no source.
scraper_at() {
  local d
  d=$(mktemp -d "$FS/store-s.XXXXXX")
  [ "$1" = none ] || source_file "$d" "$1"
  ln -sfn "$d" "$FS/var/lib/microvms/scraper/booted"
}

# ws <name> <inst>: a fresh workspace W with fs FS, the rewritten roll at
# $W/roll and stubs in $W/stubs. Behaviour files:
#   vmstate         microvm@<inst> ActiveState
#   restart-plan    one word per `systemctl restart microvm@`: ok | fail
#                   (the last word repeats)
#   up              exists once a restart succeeded: the guest answers
#   health-pre      /health before `up` (while active): `unreachable` or JSON
#   health-post     /health after `up` (default: ok and idle)
ws() {
  W=$PWD/ws/$1
  INST=$2
  FS=$W/fs
  mkdir -p "$W/stubs" "$FS"/{var/lib/microvms/$INST,lock,run/research-agent,run/research-vm-roll/$INST,run/notify,run/hc,var/lib/research-vm-roll,var/lib/research-agent,gcroots,store-a,store-b}
  local orig_path
  orig_path=$(sed -n 's/^export PATH="\(.*\):\$PATH"$/\1/p' "$roll")
  [ -n "$orig_path" ] || fail "roll script has no 'export PATH=\"...:\$PATH\"' line"
  rewrite "$roll" "$W/roll" "$FS"
  sed -i "s|^export PATH=.*|export PATH=\"$W/stubs:$orig_path:\$PATH\"|" "$W/roll"
  [ "$(grep -c '"$owner" != jonathan' "$W/roll")" = 1 ] || fail "roll script's slot-owner check changed shape"
  sed -i "s|\"\$owner\" != jonathan|\"\$owner\" != $OWNER|" "$W/roll"
  set_var "$W/roll" QUIET 2
  set_var "$W/roll" READY_TIMEOUT 4
  set_var "$W/roll" RESTART_BACKOFF 1
  set_var "$W/roll" RESTART_BACKOFF_MAX 2
  set_var "$W/roll" SLOT_WAIT 2
  ln -s "$FS/store-a" "$FS/var/lib/microvms/$INST/current"
  ln -s "$FS/store-b" "$FS/var/lib/microvms/$INST/booted"
  # Runners name their /workspace share source (the scraper's is
  # <src>/scraper): current mounts NEW, booted OLD. For the research VM the
  # scraper has already rolled to NEW, so the ordering gate passes unless a
  # case says otherwise (scraper_at).
  local sub=""
  [ "$INST" = scraper ] && sub=/scraper
  source_file "$FS/store-a" "$NEW$sub"
  source_file "$FS/store-b" "$OLD$sub"
  if [ "$INST" = research-agent ]; then
    mkdir -p "$FS/var/lib/microvms/scraper"
    scraper_at "$NEW/scraper"
  fi
  : > "$FS/lock/agent.lock.0"
  : > "$FS/lock/agent.lock.1"
  : > "$FS/lock/agent.lock.gate"
  echo active > "$W/vmstate"
  echo ok > "$W/restart-plan"
  echo unreachable > "$W/health-pre"
  echo '{"status":"ok","open_sessions":0,"pending_artifacts":0}' > "$W/health-post"
  : > "$W/calls.log"

  cat > "$W/stubs/systemctl" <<EOF
#!$BASH_BIN
echo "systemctl \$*" >> "$W/calls.log"
case "\$*" in
  "show -P ActiveState microvm@$INST.service") cat "$W/vmstate" ;;
  "show -P ActiveState research-vm-roll@$INST.service") cat "$W/rollstate" ;;
  "is-active microvm@$INST.service") cat "$W/vmstate" ;;
  "reset-failed microvm@$INST.service")
    if [ "\$(cat "$W/vmstate")" = failed ]; then echo inactive > "$W/vmstate"; fi ;;
  "restart microvm@$INST.service")
    # What the roll holds at the restart (a new open conflicts with its locks).
    for l in gate 0 1; do
      if flock -n "$FS/lock/agent.lock.\$l" true; then echo "\$l free"; else echo "\$l held"; fi
    done > "$W/at-restart"
    n=\$(grep -c "^systemctl restart microvm@" "$W/calls.log")
    w=\$(sed -n "\${n}p" "$W/restart-plan"); [ -n "\$w" ] || w=\$(tail -n 1 "$W/restart-plan")
    if [ "\$w" = ok ]; then echo active > "$W/vmstate"; : > "$W/up"; exit 0; fi
    echo failed > "$W/vmstate"; exit 1 ;;
  *) exit 0 ;;
esac
EOF
  cat > "$W/stubs/ssh-keyscan" <<EOF
#!$BASH_BIN
echo "ssh-keyscan \$*" >> "$W/calls.log"
[ -e "$W/up" ] || exit 1
echo "[127.0.0.1]:2223 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHarness"
EOF
  cat > "$W/stubs/ssh" <<EOF
#!$BASH_BIN
echo "ssh \$*" >> "$W/calls.log"
[ -e "$W/up" ] || exit 255
EOF
  cat > "$W/stubs/curl" <<EOF
#!$BASH_BIN
echo "curl \$*" >> "$W/calls.log"
[ "\$(cat "$W/vmstate")" = active ] || exit 7
if [ -e "$W/up" ]; then f="$W/health-post"; else f="$W/health-pre"; fi
[ "\$(cat "\$f")" = unreachable ] && exit 7
cat "\$f"
EOF
  cat > "$W/stubs/journalctl" <<EOF
#!$BASH_BIN
exit 0
EOF
  # Every sleep is 0.02 s; `date` stays real, so the timings above hold in
  # real seconds while the polling loops spin fast.
  cat > "$W/stubs/sleep" <<EOF
#!$BASH_BIN
exec $REALSLEEP 0.02
EOF
  chmod +x "$W"/stubs/*
}

# run_roll [timeout]: run it to completion; sets RC and ELAPSED.
run_roll() {
  local t0
  t0=$(date +%s)
  timeout "${1:-30}" bash "$W/roll" "$INST" > "$W/out.log" 2>&1
  RC=$?
  ELAPSED=$(( $(date +%s) - t0 ))
}

calls() { grep -c "^systemctl $1" "$W/calls.log" || true; }
held() { ! flock -n "$FS/lock/agent.lock.$1" true; }
marker() { [ -e "$FS/run/research-agent/rolling" ]; }
logs() { grep -qF "$1" "$W/out.log"; }

# The research-agent watchdog, paths moved under this workspace's fs.
hc() {
  rewrite "$healthcheck" "$W/hc.sh" "$FS"
  PATH="$W/stubs:$PATH" bash "$W/hc.sh" >> "$W/hc.log" 2>&1
}

# ---- F6: a failed VM start during a roll ---------------------------------

# Dead: every start fails. The roll re-starts it with back-off while it holds
# every slot and the marker (the watchdog skips meanwhile), and at the
# ceiling gives both back, notifies and exits 1; the watchdog then restarts
# the failed VM itself.
ws f6-dead research-agent
echo fail > "$W/restart-plan"
set_var "$W/roll" READY_TIMEOUT 6
timeout 30 bash "$W/roll" "$INST" > "$W/out.log" 2>&1 &
pid=$!
for _ in $(seq 100); do marker && break; "$REALSLEEP" 0.05; done
"$REALSLEEP" 1
marker || fail "f6-dead: no marker while the roll waits"
held 0 && held 1 || fail "f6-dead: the roll must hold every slot while within its ceiling"
echo active > "$W/rollstate"
hc
grep -q 'drained roll in progress' "$W/hc.log" || fail "f6-dead: the watchdog probed during the roll"
grep -q 'restart --no-block' "$W/calls.log" && fail "f6-dead: the watchdog restarted the VM during the roll"
wait "$pid"
RC=$?
[ "$RC" = 1 ] || fail "f6-dead: a roll past its ceiling must exit 1, got rc=$RC"
marker && fail "f6-dead: marker left after the roll gave up"
held 0 || held 1 && fail "f6-dead: a slot is still held after the roll gave up"
logs "released every slot and the marker" || fail "f6-dead: no give-up notice"
[ -s "$FS/run/notify/roll-research-agent" ] || fail "f6-dead: no notification written"
n=$(calls "restart microvm@research-agent.service")
r=$(calls "reset-failed microvm@research-agent.service")
[ "$n" -ge 3 ] || fail "f6-dead: expected the first restart and >=2 retries, got $n restarts"
[ "$r" -ge 2 ] || fail "f6-dead: every retry must reset-failed first, got $r"
# Back-off: 1 s, then 2 s (the cap); a 6 s ceiling admits at most 4 retries.
[ "$n" -le 5 ] || fail "f6-dead: $n restarts within 6 s: no back-off"
echo failed > "$W/rollstate"
: > "$W/hc.log"
hc
grep -q 'unit is failed; restarting' "$W/hc.log" || fail "f6-dead: after the roll gave up the watchdog must restart the failed VM"
grep -q 'restart --no-block microvm@research-agent.service' "$W/calls.log" || fail "f6-dead: watchdog issued no restart"
echo "f6-dead: rc=1 restarts=$n reset-failed=$r; watchdog skipped during, restarted after: ok"

# Recovers: the first start fails, the retry succeeds; the roll completes.
ws f6-recover research-agent
printf 'fail\nok\n' > "$W/restart-plan"
run_roll
[ "$RC" = 0 ] || fail "f6-recover: rc=$RC"
[ "$(calls "restart microvm@research-agent.service")" = 2 ] || fail "f6-recover: expected 2 starts"
[ "$(calls "reset-failed microvm@research-agent.service")" = 1 ] || fail "f6-recover: expected 1 reset-failed"
logs ": ready" && logs ": released" || fail "f6-recover: not ready/released"
marker && fail "f6-recover: marker left"
echo "f6-recover: rc=0 after one retry: ok"

# The scraper instance takes the same path (its readiness is /health).
ws f6-scraper scraper
echo fail > "$W/restart-plan"
echo '{"status":"ok","open_sessions":0,"pending_artifacts":0}' > "$W/health-pre"
run_roll
[ "$RC" = 1 ] || fail "f6-scraper: rc=$RC"
[ "$ELAPSED" -le 12 ] || fail "f6-scraper: took ${ELAPSED}s against a 4 s ceiling"
[ "$(calls "reset-failed microvm@scraper.service")" -ge 1 ] || fail "f6-scraper: no reset-failed"
marker && fail "f6-scraper: marker left"
echo "f6-scraper: rc=1 in ${ELAPSED}s: ok"

# ---- F7: a scraper whose health is broken; the per-cycle slot bound -------

# Unreachable for the whole cap, never busy: idleness unobservable with every
# slot held, so it rolls anyway (once) instead of deferring forever.
ws f7-unreachable scraper
echo unreachable > "$W/health-pre"
run_roll
[ "$RC" = 0 ] || fail "f7-unreachable: rc=$RC"
[ "$(calls "restart microvm@scraper.service")" = 1 ] || fail "f7-unreachable: expected one restart"
[ "$(calls "restart research-vm-roll-retry")" = 0 ] || fail "f7-unreachable: deferred instead of rolling"
logs "rolling anyway" && logs ": released" || fail "f7-unreachable: no roll-anyway / release"
marker && fail "f7-unreachable: marker left"
echo "f7-unreachable: rolled after the cap: ok"

# Malformed counters: the same.
ws f7-malformed scraper
echo '{"status":"ok","open_sessions":"x","pending_artifacts":0}' > "$W/health-pre"
run_roll
[ "$RC" = 0 ] || fail "f7-malformed: rc=$RC"
[ "$(calls "restart microvm@scraper.service")" = 1 ] || fail "f7-malformed: expected one restart"
[ "$(calls "restart research-vm-roll-retry")" = 0 ] || fail "f7-malformed: deferred instead of rolling"
logs "rolling anyway" || fail "f7-malformed: no roll-anyway"
echo "f7-malformed: rolled after the cap: ok"

# Busy keeps deferring: no restart, every slot back, retry armed, within the cap.
ws f7-busy scraper
echo '{"status":"ok","open_sessions":1,"pending_artifacts":0}' > "$W/health-pre"
run_roll
[ "$RC" = 0 ] || fail "f7-busy: rc=$RC"
[ "$(calls "restart microvm@scraper.service")" = 0 ] || fail "f7-busy: restarted a busy scraper"
[ "$(calls "restart research-vm-roll-retry-scraper.timer")" = 1 ] || fail "f7-busy: retry timer not armed"
logs "not idle after 2s (busy 1 0)" && logs "deferred; every slot released" || fail "f7-busy: no deferral"
held 0 || held 1 && fail "f7-busy: a slot is still held"
[ "$ELAPSED" -le 8 ] || fail "f7-busy: held the slots ${ELAPSED}s against a 2 s cap"
echo "f7-busy: deferred in ${ELAPSED}s: ok"

# Busy once, then unreachable: a scraper that reported work in the window
# is not restarted on the strength of later failed probes.
ws f7-busy-then-bad scraper
cat > "$W/stubs/curl" <<STUB
#!$BASH_BIN
echo "curl \$*" >> "$W/calls.log"
if [ "\$(grep -c '^curl' "$W/calls.log")" = 1 ]; then
  echo '{"status":"ok","open_sessions":0,"pending_artifacts":2}'; exit 0
fi
exit 7
STUB
run_roll
[ "$RC" = 0 ] || fail "f7-busy-then-bad: rc=$RC"
[ "$(calls "restart microvm@scraper.service")" = 0 ] || fail "f7-busy-then-bad: restarted over pending artifacts"
logs "(busy 0 2)" || fail "f7-busy-then-bad: deferral does not name the busy verdict"
echo "f7-busy-then-bad: deferred: ok"

# A run holds slot 1 past SLOT_WAIT: slot 0 is not kept behind it; the roll
# gives it back and defers, for either VM.
ws slot-wait research-agent
flock "$FS/lock/agent.lock.1" "$REALSLEEP" 30 &
holder=$!
for _ in $(seq 100); do held 1 && break; "$REALSLEEP" 0.05; done
run_roll
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
[ "$RC" = 0 ] || fail "slot-wait: rc=$RC"
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "slot-wait: restarted without every slot"
[ "$(calls "restart research-vm-roll-retry-research-agent.timer")" = 1 ] || fail "slot-wait: retry timer not armed"
logs "slot 1 still held by a run after 2s" || fail "slot-wait: no bounded-wait notice"
held 0 && fail "slot-wait: slot 0 still held"
[ "$ELAPSED" -le 8 ] || fail "slot-wait: took ${ELAPSED}s against a 2 s slot wait"
[ -s "$FS/var/lib/research-vm-roll/research-agent.pending-since" ] || fail "slot-wait: pending-since not recorded"
echo "slot-wait: deferred in ${ELAPSED}s: ok"

# ---- Ordering: the research VM rolls only onto code the scraper runs -----

GATE_MSG="the research VM rolls after it"

# The scraper still runs OLD: the research roll defers before the drain (no
# slot taken, so no call queues behind a roll that cannot happen), restarts
# nothing, arms its retry and records the pending time.
ws a-gated research-agent
scraper_at "$OLD/scraper"
run_roll
[ "$RC" = 0 ] || fail "a-gated: rc=$RC"
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "a-gated: rolled the research VM ahead of the scraper"
logs "deferred; every slot released" && logs "the scraper still runs $OLD, not $NEW; $GATE_MSG" \
  || fail "a-gated: no deferral naming the scraper's code"
logs "holding slot" && fail "a-gated: took a slot for a roll the scraper's code forbids"
[ "$(calls "restart research-vm-roll-retry-research-agent.timer")" = 1 ] || fail "a-gated: retry timer not armed"
[ -s "$FS/var/lib/research-vm-roll/research-agent.pending-since" ] || fail "a-gated: pending-since not recorded"
held 0 || held 1 && fail "a-gated: a slot is still held"
echo "a-gated: deferred before the drain: ok"

# The scraper's booted runner names no source: not proven, fail closed.
ws a-unreadable research-agent
scraper_at none
run_roll
[ "$RC" = 0 ] || fail "a-unreadable: rc=$RC"
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "a-unreadable: rolled on an unreadable scraper source"
logs "the scraper's booted runner names no store workspace source" || fail "a-unreadable: no deferral reason"
echo "a-unreadable: deferred: ok"

# Re-checked with every slot held: the scraper passes the first check, then
# (while the roll waits for slot 1) its booted runner goes back to OLD; the
# roll that wins every slot must defer, not boot NEW ahead of it.
ws a-recheck research-agent
# SLOT_WAIT counts whole seconds, so 2 can leave as little as ~1 s of wait:
# under load the 1.2 s holder could outlast it and the roll defer on the
# slot wait instead of at the re-check. 4 leaves at least 3 s.
set_var "$W/roll" SLOT_WAIT 4
flock "$FS/lock/agent.lock.1" bash -c "'$REALSLEEP' 0.6; ln -sfn '$FS/store-b-scraper' '$FS/var/lib/microvms/scraper/booted'; '$REALSLEEP' 0.6" &
holder=$!
source_file "$FS/store-b-scraper" "$OLD/scraper"
for _ in $(seq 100); do held 1 && break; "$REALSLEEP" 0.05; done
run_roll
wait "$holder" 2>/dev/null
[ "$RC" = 0 ] || fail "a-recheck: rc=$RC"
logs "waiting for slot 1" || fail "a-recheck: precondition: the first check must pass and the roll wait for slot 1"
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "a-recheck: rolled after the scraper went back to OLD"
logs "the scraper still runs $OLD, not $NEW" || fail "a-recheck: no deferral at the held-slots check"
held 0 || held 1 && fail "a-recheck: a slot is still held"
echo "a-recheck: deferred with every slot held: ok"

# The scraper at NEW: the research roll goes (f6-recover rolls the same way).
ws a-reached research-agent
run_roll
[ "$RC" = 0 ] || fail "a-reached: rc=$RC"
[ "$(calls "restart microvm@research-agent.service")" = 1 ] || fail "a-reached: did not roll with the scraper at NEW"
logs "$GATE_MSG" && fail "a-reached: deferred although the scraper runs NEW"
echo "a-reached: rolled: ok"

# Every scraper roll run that ends starts the research roll: after a roll,
# and on a run that finds nothing to do.
ws a-kick scraper
echo '{"status":"ok","open_sessions":0,"pending_artifacts":0}' > "$W/health-pre"
run_roll
[ "$RC" = 0 ] || fail "a-kick: rc=$RC"
[ "$(calls "restart microvm@scraper.service")" = 1 ] || fail "a-kick: precondition: the scraper must roll"
grep -qx "systemctl start --no-block research-vm-roll@research-agent.service" "$W/calls.log" \
  || fail "a-kick: the scraper's roll did not start the research roll"
ws a-kick-idle scraper
rm "$FS/var/lib/microvms/scraper/booted"
ln -s "$FS/store-a" "$FS/var/lib/microvms/scraper/booted"
run_roll
[ "$RC" = 0 ] || fail "a-kick-idle: rc=$RC"
logs "not needed: booted == current" || fail "a-kick-idle: precondition: nothing to roll"
grep -qx "systemctl start --no-block research-vm-roll@research-agent.service" "$W/calls.log" \
  || fail "a-kick-idle: a scraper run with nothing to do did not start the research roll"
echo "a-kick: the scraper's roll starts the research roll: ok"

# ---- Drain gate: agent.lock.gate, taken before slot 0 -------------------
#
# A gate-aware research server (research-agent #52) admits a call only under
# LOCK_SH|LOCK_NB on the gate, so the roll's exclusive hold stops new
# admissions while it drains; a slot-only (older) server ignores it and the
# slots alone still bound the roll. The gate's wait counts against the same
# SLOT_WAIT deadline as the slots.

gate_held() { ! flock -n "$FS/lock/agent.lock.gate" true; }

# bg_roll [timeout]: start the roll in the background as its own process
# group (timeout(1) makes itself the group leader), so a kill reaches the
# roll and every child it forked, as systemd's control-group stop does.
bg_roll() {
  timeout "${1:-60}" bash "$W/roll" "$INST" > "$W/out.log" 2>&1 &
  ROLL=$!
  local pgrp _
  # timeout(1) calls setpgid once it runs, not at the fork.
  for _ in $(seq 100); do
    pgrp=$(cut -d' ' -f5 "/proc/$ROLL/stat" 2>/dev/null || true)
    [ "$pgrp" = "$ROLL" ] && break
    "$REALSLEEP" 0.02
  done
  [ "$pgrp" = "$ROLL" ] || fail "$CASE: precondition: the background roll is not its own process group ($pgrp != $ROLL)"
}
# wait_log <text>: up to 10 s for the roll to log <text>.
wait_log() {
  local _
  for _ in $(seq 200); do logs "$1" && return 0; "$REALSLEEP" 0.05; done
  fail "$CASE: the roll never logged '$1'"
}
# hold_until <lockfile> <flag>: a run holding <lockfile> until <flag> exists.
hold_until() {
  flock -x "$1" bash -c "until [ -e '$2' ]; do '$REALSLEEP' 0.05; done" &
  HOLDER=$!
  for _ in $(seq 100); do ! flock -n "$1" true && return 0; "$REALSLEEP" 0.05; done
  fail "$CASE: precondition: could not hold $1"
}
at_restart() { grep -qx "$1" "$W/at-restart" 2>/dev/null; }

# The gate before slot 0: while another holder has the gate, the roll takes
# no slot and restarts nothing; once it is free, the roll drains and rolls.
CASE=gate-first
ws "$CASE" research-agent
set_var "$W/roll" SLOT_WAIT 20
hold_until "$FS/lock/agent.lock.gate" "$W/release-gate"
bg_roll
"$REALSLEEP" 1
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "$CASE: rolled while another held the drain gate"
held 0 && fail "$CASE: took slot 0 before the drain gate"
held 1 && fail "$CASE: took slot 1 before the drain gate"
touch "$W/release-gate"; wait "$HOLDER"
wait "$ROLL"; RC=$?
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
[ "$(calls "restart microvm@research-agent.service")" = 1 ] || fail "$CASE: did not roll once the gate was free"
at_restart "gate held" && at_restart "0 held" && at_restart "1 held" || fail "$CASE: at the restart the roll must hold the gate and every slot: $(cat "$W/at-restart" 2>/dev/null)"
gate_held && fail "$CASE: the gate is still held after the roll"
echo "$CASE: no slot before the gate; rolled once it was free: ok"

# Normal exit: the gate is held through the restart and released after.
CASE=gate-exit
ws "$CASE" research-agent
run_roll
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
at_restart "gate held" || fail "$CASE: the gate was not held at the restart: $(cat "$W/at-restart" 2>/dev/null)"
gate_held && fail "$CASE: the gate is still held after a completed roll"
held 0 || held 1 && fail "$CASE: a slot is still held after a completed roll"
echo "$CASE: held through the restart, released at exit: ok"

# Defer: a run holds slot 1 past SLOT_WAIT; the roll held the gate and slot 0
# while it waited, and gives both back when it defers.
CASE=gate-defer
ws "$CASE" research-agent
set_var "$W/roll" SLOT_WAIT 3
hold_until "$FS/lock/agent.lock.1" "$W/release-1"
bg_roll
wait_log "waiting for slot 1"
gate_held || fail "$CASE: the gate is not held while the roll waits for slot 1"
wait "$ROLL"; RC=$?
touch "$W/release-1"; wait "$HOLDER"
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
logs "deferred; every slot released" || fail "$CASE: did not defer"
gate_held && fail "$CASE: the gate is still held after a deferral"
held 0 && fail "$CASE: slot 0 is still held after a deferral"
echo "$CASE: released on defer: ok"

# Kill (SIGTERM and SIGKILL to the whole group, as a systemd stop): the gate
# and every slot come back while a run still holds slot 1.
for sig in TERM KILL; do
  CASE=gate-kill-$sig
  ws "$CASE" research-agent
  set_var "$W/roll" SLOT_WAIT 30
  hold_until "$FS/lock/agent.lock.1" "$W/release-1"
  bg_roll
  wait_log "waiting for slot 1"
  gate_held && held 0 || fail "$CASE: precondition: the roll must hold the gate and slot 0 while it waits"
  kill -s "$sig" -- "-$ROLL"
  wait "$ROLL"
  gate_held && fail "$CASE: the gate is still held after SIG$sig"
  held 0 && fail "$CASE: slot 0 is still held after SIG$sig"
  held 1 || fail "$CASE: precondition: the run's slot 1 must survive the roll's kill"
  touch "$W/release-1"; wait "$HOLDER"
  echo "$CASE: released on SIG$sig: ok"
done

# One budget: the gate's wait and the slots' share SLOT_WAIT. The gate is
# held 2 s, then slot 1 for good; SLOT_WAIT 4 defers ~4 s after the start
# (two separate budgets would take 2 + 4 = 6 s or more).
CASE=gate-budget
ws "$CASE" research-agent
set_var "$W/roll" SLOT_WAIT 4
flock -x "$FS/lock/agent.lock.gate" "$REALSLEEP" 2 &
gholder=$!
for _ in $(seq 100); do gate_held && break; "$REALSLEEP" 0.05; done
hold_until "$FS/lock/agent.lock.1" "$W/release-1"
run_roll
wait "$gholder"
touch "$W/release-1"; wait "$HOLDER"
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
logs "waiting for the drain gate" || fail "$CASE: precondition: the roll must have waited for the gate"
logs "slot 1 still held by a run after 4s" || fail "$CASE: no bounded slot-wait notice"
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "$CASE: restarted without every slot"
[ "$ELAPSED" -le 5 ] || fail "$CASE: took ${ELAPSED}s: the gate's wait must count against the 4 s SLOT_WAIT, not add to it"
gate_held && fail "$CASE: the gate is still held after a deferral"
echo "$CASE: one ${ELAPSED}s budget for gate and slots: ok"

# The gate held past SLOT_WAIT (another roll): defer holding nothing.
CASE=gate-wait
ws "$CASE" research-agent
hold_until "$FS/lock/agent.lock.gate" "$W/release-gate"
run_roll
touch "$W/release-gate"; wait "$HOLDER"
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "$CASE: rolled without the gate"
logs "drain gate still held after 2s" || fail "$CASE: no bounded gate-wait notice"
logs "deferred; every slot released" || fail "$CASE: did not defer"
logs "holding slot" && fail "$CASE: took a slot without the gate"
[ "$(calls "restart research-vm-roll-retry-research-agent.timer")" = 1 ] || fail "$CASE: retry timer not armed"
[ "$ELAPSED" -le 6 ] || fail "$CASE: took ${ELAPSED}s against a 2 s SLOT_WAIT"
echo "$CASE: deferred in ${ELAPSED}s: ok"

# The gate file is jonathan's (tmpfiles); never created or followed by root.
CASE=gate-missing
ws "$CASE" research-agent
rm "$FS/lock/agent.lock.gate"
run_roll
[ "$RC" = 1 ] || fail "$CASE: a missing gate file must be a configuration error (exit 1), got rc=$RC"
[ -e "$FS/lock/agent.lock.gate" ] && fail "$CASE: the roll created the gate file"
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "$CASE: rolled without the gate"
[ -s "$FS/run/notify/roll-research-agent" ] || fail "$CASE: no notification written"
logs "agent.lock.gate" || fail "$CASE: the error does not name the gate file"
held 0 || held 1 && fail "$CASE: a slot is still held"
echo "$CASE: configuration error, not created: ok"

CASE=gate-symlink
ws "$CASE" research-agent
rm "$FS/lock/agent.lock.gate"
: > "$FS/lock/elsewhere"
ln -s "$FS/lock/elsewhere" "$FS/lock/agent.lock.gate"
run_roll
[ "$RC" = 1 ] || fail "$CASE: a symlinked gate file must be a configuration error (exit 1), got rc=$RC"
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "$CASE: rolled through a symlinked gate"
echo "$CASE: configuration error: ok"

# ---- The roll drains against both server generations --------------------

# start_server slots|gate: a research server's admission loop over the two
# slots, a 0.05 s tick and 0.3 s runs. `slots` (pre-#52): LOCK_NB on each
# slot. `gate` (#52): only under LOCK_SH|LOCK_NB on the gate, dropped once a
# slot is won; a held gate is a refusal. Each admission is logged while the
# gate is still held shared, so it happens before any exclusive gate holder.
start_server() {
  cat > "$W/server.sh" <<STUB
mode=\$1
while [ ! -e "$W/stop" ]; do
  won=""
  exec {g}<"$FS/lock/agent.lock.gate"
  if [ "\$mode" = slots ] || flock -n -s "\$g"; then
    for i in 0 1; do
      exec {s}<"$FS/lock/agent.lock.\$i"
      if flock -n -x "\$s"; then won=\$i; break; fi
      exec {s}<&-
    done
    [ -n "\$won" ] && echo "\$won" >> "$W/admissions"
  else
    echo refused >> "$W/refusals"
  fi
  exec {g}<&-
  if [ -n "\$won" ]; then "$REALSLEEP" 0.3; exec {s}<&-; fi
  "$REALSLEEP" 0.05
done
STUB
  : > "$W/admissions"
  : > "$W/refusals"
  bash "$W/server.sh" "$1" &
  SERVER=$!
  for _ in $(seq 100); do [ -s "$W/admissions" ] && return 0; "$REALSLEEP" 0.05; done
  fail "$CASE: precondition: the stub server admitted nothing"
}
admitted() { wc -l < "$W/admissions"; }

# A long run holds slot 0; the server cycles short runs on slot 1. The roll
# waits for slot 0, then drains slot 1 and rolls.
for mode in slots gate; do
  CASE=drain-$mode
  ws "$CASE" research-agent
  set_var "$W/roll" SLOT_WAIT 20
  hold_until "$FS/lock/agent.lock.0" "$W/release-0"
  start_server "$mode"
  bg_roll
  wait_log "waiting for slot 0"
  n0=$(admitted)
  "$REALSLEEP" 1
  n1=$(admitted)
  if [ "$mode" = gate ]; then
    [ "$n1" = "$n0" ] || fail "$CASE: the gate-aware server admitted $((n1 - n0)) run(s) while the roll held the gate"
    [ -s "$W/refusals" ] || fail "$CASE: the gate-aware server was never refused"
  else
    [ "$n1" -gt "$n0" ] || fail "$CASE: precondition: a slot-only server ignores the gate and keeps serving slot 1"
  fi
  touch "$W/release-0"; wait "$HOLDER"
  wait "$ROLL"; RC=$?
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
  [ "$(calls "restart microvm@research-agent.service")" = 1 ] || fail "$CASE: did not drain and roll"
  at_restart "gate held" && at_restart "0 held" && at_restart "1 held" || fail "$CASE: at the restart the roll must hold the gate and every slot: $(cat "$W/at-restart" 2>/dev/null)"
  n2=$(admitted)
  for _ in $(seq 100); do [ "$(admitted)" -gt "$n2" ] && break; "$REALSLEEP" 0.05; done
  [ "$(admitted)" -gt "$n2" ] || fail "$CASE: the server admitted nothing after the roll released"
  touch "$W/stop"; wait "$SERVER"
  echo "$CASE: drained ($mode server: $((n1 - n0)) admission(s) in 1 s of the drain): ok"
done
