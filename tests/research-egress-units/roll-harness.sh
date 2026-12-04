# The GENERATED research-vm-roll script (the unit's own ExecStart), run
# against a private file tree with systemctl, curl, ssh-keyscan, ssh and
# sleep stubbed; and the research-agent watchdog script beside it. Time is
# real; the timings are shrunk by rewriting their assignments in a copy.
#
# Inputs (env): roll (the generated script), healthcheck and
# scraperHealthcheck (the two watchdogs' filled script texts).
set -uo pipefail

fail() {
  echo "FAIL: $*"
  for f in "${W:-/nonexistent}"/{out.log,calls.log,hc.log}; do
    [ -f "$f" ] && { echo "=== $f ==="; cat "$f"; }
  done
  stop_jobs
  exit 1
}
# stop_jobs: what a failed case leaves running (slot holders, the stub
# server, background rolls) would keep the slots and the harness's output
# open: release every holder and server by its flag, kill every job (a
# roll's whole process group), and reap them.
stop_jobs() {
  local f p
  for f in "$PWD"/ws/*/*.held; do [ -e "$f" ] && : > "${f%.held}"; done
  for f in "$PWD"/ws/*; do [ -d "$f" ] && : > "$f/stop"; done
  for p in $(jobs -p); do kill -- "-$p" 2>/dev/null || kill "$p" 2>/dev/null; done
  wait 2>/dev/null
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
      -e "s|/run/scraper-healthcheck|$fs/run/hc|g" \
      -e "s|/run/research-vm-roll/|$fs/run/research-vm-roll/|g" \
      -e "s|/run/microvm-healthcheck-notify/|$fs/run/notify/|g" \
      -e "s|/nix/var/nix/gcroots/|$fs/gcroots/|g" \
      -e "s|/var/lib/research-vm-roll/|$fs/var/lib/research-vm-roll/|g" \
      -e "s|/var/lib/research-agent/|$fs/var/lib/research-agent/|g" \
      "$src" > "$dst"
  if grep -nE '(^|[^a-z])/(var/lib/microvms|run/research-agent|home/jonathan|nix/var/nix/gcroots|run/microvm-healthcheck-notify|var/lib/research-vm-roll|run/research-vm-roll|var/lib/research-agent|run/scraper-healthcheck)' "$dst" \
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
#   health-pre      /health before `up` (while active): `unreachable` or JSON;
#                   for the research VM, the scraper's /health (ok unless set)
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
  echo active > "$W/vmstate"
  echo ok > "$W/restart-plan"
  if [ "$INST" = scraper ]; then echo unreachable; else echo '{"status":"ok"}'; fi > "$W/health-pre"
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
    # Who holds each slot at the restart. A fresh open that cannot lock it
    # says only that SOMEONE holds it (a call, say): "held" means the roll's
    # own descriptor, inherited here, has the lock (its fdinfo lists it; read
    # only, so a lock freed meanwhile is never taken for the roll); "other",
    # another process.
    for l in 0 1; do
      s=free
      if ! flock -n "$FS/lock/agent.lock.\$l" true; then
        s=other
        for fd in /proc/\$\$/fd/*; do
          [ "\$(readlink "\$fd")" = "$FS/lock/agent.lock.\$l" ] \\
            && grep -q '^lock:.* FLOCK .* WRITE ' "/proc/\$\$/fdinfo/\${fd##*/}" && s=held
        done
      fi
      echo "\$l \$s"
    done > "$W/at-restart"
    date +%s%N >> "$W/restart-times"
    [ -f "$W/on-restart" ] && bash "$W/on-restart"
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
# The scraper's /health: down with the scraper VM (the research VM's state
# says nothing about it).
if [ "$INST" = scraper ]; then [ "\$(cat "$W/vmstate")" = active ] || exit 7; fi
if [ "$INST" = scraper ] && [ -e "$W/up" ]; then f="$W/health-post"; else f="$W/health-pre"; fi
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

# The workspace instance's watchdog, paths moved under its fs. HC_ONLINE=1:
# the research-agent one's host_online gate passes (no network here; the
# scraper's has none).
hc() {
  local src=$healthcheck
  [ "$INST" = scraper ] && src=$scraperHealthcheck
  rewrite "$src" "$W/hc.sh" "$FS"
  if [ "${HC_ONLINE:-0}" = 1 ] && [ "$INST" = research-agent ]; then
    [ "$(grep -c '^host_online() {$' "$W/hc.sh")" = 1 ] || fail "the watchdog's host_online changed shape"
    sed -i 's/^host_online() {$/host_online() { return 0;/' "$W/hc.sh"
  fi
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
order=$(grep -oE '^systemctl (restart|reset-failed) microvm@research-agent\.service$' "$W/calls.log" | cut -d' ' -f2 | tr '\n' ' ')
[[ "$order" =~ ^restart\ (reset-failed\ restart\ )+$ ]] || fail "f6-dead: a retry not preceded by its own reset-failed: $order"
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
set_var "$W/roll" SLOT_WAIT 4
# A loaded builder: the roll reaches its first check late (need()'s
# systemctl answers after 0.7 s); the choreography must not depend on that.
mv "$W/stubs/systemctl" "$W/stubs/systemctl.real"
cat > "$W/stubs/systemctl" <<STUB
#!$BASH_BIN
[ "\$*" = "show -P ActiveState microvm@research-agent.service" ] && "$REALSLEEP" 0.7
exec "$W/stubs/systemctl.real" "\$@"
STUB
chmod +x "$W/stubs/systemctl"
# The holder flips the scraper's booted runner back to OLD only once the
# roll waits for slot 1 (its first check passed), then releases slot 1: the
# roll wins every slot after the flip, whatever the timing.
source_file "$FS/store-b-scraper" "$OLD/scraper"
cat > "$W/holder.sh" <<STUB
for _ in \$(seq 400); do
  grep -qF 'waiting for slot 1' "$W/out.log" 2>/dev/null && break
  "$REALSLEEP" 0.05
done
ln -sfn "$FS/store-b-scraper" "$FS/var/lib/microvms/scraper/booted"
STUB
flock "$FS/lock/agent.lock.1" bash "$W/holder.sh" &
holder=$!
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

# ---- Probe-first drain ----------------------------------------------------
#
# The roll probes every slot with LOCK_NB and holds them only when all are
# free. Otherwise it gives back what it took and blocks on the busy slot
# holding nothing, so the other slots keep serving calls (N-1 capacity)
# while a long run finishes; once it wins that slot it keeps it and takes
# the rest in order. One deadline, SLOT_WAIT s from the start, bounds it all.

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
# hold_until <lockfile> <flag>: a run holding <lockfile> until <flag> exists
# (HOLDER is its pid). Fails when the slot cannot be had at once.
# The holder flags itself (never probed with a lock of our own, which could
# make its LOCK_NB fail).
hold_until() {
  flock -n -x "$1" bash -c "touch '$2.held'; until [ -e '$2' ]; do '$REALSLEEP' 0.05; done" &
  HOLDER=$!
  for _ in $(seq 100); do
    [ -e "$2.held" ] && return 0
    kill -0 "$HOLDER" 2>/dev/null || fail "$CASE: $1 is not free for a run"
    "$REALSLEEP" 0.05
  done
  fail "$CASE: precondition: could not hold $1"
}
at_restart() { grep -qx "$1" "$W/at-restart" 2>/dev/null; }
line_of() { grep -nF "$1" "$W/out.log" | head -n 1 | cut -d: -f1; }

# start_server [run s]: a slot-only research server's admission loop over
# the two slots (LOCK_NB on each, as research() does), a 0.05 s tick, runs
# of 0.3 s unless given.
start_server() {
  local run=${1:-0.3}
  cat > "$W/server.sh" <<STUB
while [ ! -e "$W/stop" ]; do
  won=""
  for i in 0 1; do
    exec {s}<"$FS/lock/agent.lock.\$i"
    if flock -n -x "\$s"; then won=\$i; break; fi
    exec {s}<&-
  done
  if [ -n "\$won" ]; then
    echo "\$won" >> "$W/admissions"
    "$REALSLEEP" $run
    exec {s}<&-
  fi
  "$REALSLEEP" 0.05
done
STUB
  : > "$W/admissions"
  bash "$W/server.sh" &
  SERVER=$!
  for _ in $(seq 100); do [ -s "$W/admissions" ] && return 0; "$REALSLEEP" 0.05; done
  fail "$CASE: the stub server admitted nothing"
}
admitted() { wc -l < "$W/admissions"; }
# admitted_after <n>: up to 10 s for an admission past <n>.
admitted_after() {
  local _
  for _ in $(seq 200); do [ "$(admitted)" -gt "$1" ] && return 0; "$REALSLEEP" 0.05; done
  return 1
}

# One slot busy: the roll holds no slot while it waits for it, so calls keep
# being admitted on the free one; when the run ends the roll drains and rolls.
# The server starts only once the roll waits: a call mid-run on slot 0 at the
# probe would make slot 0 the slot waited for (the first busy one).
CASE=probe-free
ws "$CASE" research-agent
set_var "$W/roll" SLOT_WAIT 20
hold_until "$FS/lock/agent.lock.1" "$W/release-1"
bg_roll
wait_log "waiting for slot 1"
# Calls of 1.2 s (a slow builder): a fixed look one second on would see none.
start_server 1.2
n0=$(admitted)
admitted_after "$n0" || fail "$CASE: no call was admitted on the free slot 0 while the roll waited for slot 1"
n1=$(admitted)
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "$CASE: rolled while a run held slot 1"
touch "$W/release-1"; wait "$HOLDER"
wait "$ROLL"; RC=$?
touch "$W/stop"; wait "$SERVER"
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
[ "$(calls "restart microvm@research-agent.service")" = 1 ] || fail "$CASE: did not drain and roll once slot 1 was free"
at_restart "0 held" && at_restart "1 held" || fail "$CASE: at the restart the roll must hold every slot: $(cat "$W/at-restart" 2>/dev/null)"
echo "$CASE: $((n1 - n0)) more call(s) admitted during the wait, then rolled: ok"

# The busy slot frees: the roll takes it and keeps it, then waits for the
# rest in order (here slot 0, which a call took during the first wait).
CASE=probe-then-drain
ws "$CASE" research-agent
set_var "$W/roll" SLOT_WAIT 20
hold_until "$FS/lock/agent.lock.1" "$W/release-1"; h1=$HOLDER
bg_roll
wait_log "waiting for slot 1"
hold_until "$FS/lock/agent.lock.0" "$W/release-0"; h0=$HOLDER
touch "$W/release-1"; wait "$h1"
wait_log "waiting for slot 0"
held 1 || fail "$CASE: the roll must keep slot 1 once won, while it waits for slot 0"
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "$CASE: rolled while a run held slot 0"
touch "$W/release-0"; wait "$h0"
wait "$ROLL"; RC=$?
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
[ "$(calls "restart microvm@research-agent.service")" = 1 ] || fail "$CASE: did not roll"
at_restart "0 held" && at_restart "1 held" || fail "$CASE: at the restart the roll must hold every slot: $(cat "$W/at-restart" 2>/dev/null)"
[ "$(line_of "holding slot 1")" -lt "$(line_of "holding slot 0")" ] || fail "$CASE: slot 1 (the one waited for) must be won first"
echo "$CASE: won the busy slot, then drained the rest: ok"

# One deadline: slot 1 busy 4 s into the budget, then slot 0 (taken by a
# call meanwhile) for good; SLOT_WAIT 6 defers ~6 s after the start, not
# 4 + 6. The roll counts whole seconds (deadline = start second + SLOT_WAIT,
# and a flock -w on the seconds left can run up to 1 s past it), so one
# budget ends between SLOT_WAIT - 1 and SLOT_WAIT + 1 s after its start:
# 5-7 s here. Two budgets end over 4 + 5 = 9 s. All three times are taken
# inside the roll or against its stamp, in milliseconds: the budget's start
# where it sets DEADLINE, its end where it gives up on slot 0 (start-up
# before and the deferral after are not the budget's), and slot 1's release
# from its start (over 2 s in, or a second budget would end under 8 s too).
CASE=probe-deadline
ws "$CASE" research-agent
set_var "$W/roll" SLOT_WAIT 6
[ "$(grep -c '^ *DEADLINE=\$(( \$(date +%s) + SLOT_WAIT ))$' "$W/roll")" = 1 ] || fail "$CASE: the roll's budget start changed shape"
[ "$(grep -c '^ *log "slot \$i still held by a run after' "$W/roll")" = 1 ] || fail "$CASE: the roll's budget end changed shape"
stamp="date +%s%N > '$W/budget-start'"
sed -i 's|^ *DEADLINE=\$(( \$(date +%s) + SLOT_WAIT ))$|&; '"$stamp"'|' "$W/roll"
stamp="date +%s%N > '$W/budget-end';"
sed -i 's|^\( *\)\(log "slot \$i still held by a run after\)|\1'"$stamp"' \2|' "$W/roll"
flock -x "$FS/lock/agent.lock.1" bash -c "until [ -e '$W/budget-start' ]; do '$REALSLEEP' 0.02; done; '$REALSLEEP' 4; date +%s%N > '$W/slot1-freed'" &
h1=$!
for _ in $(seq 100); do held 1 && break; "$REALSLEEP" 0.05; done
bg_roll
wait_log "waiting for slot 1"
hold_until "$FS/lock/agent.lock.0" "$W/release-0"
wait "$ROLL"; RC=$?
wait "$h1"
t_start=$(cat "$W/budget-start"); t_end=$(cat "$W/budget-end" 2>/dev/null || echo 0)
FREED_MS=$(( ($(cat "$W/slot1-freed") - t_start) / 1000000 ))
ELAPSED_MS=$(( (t_end - t_start) / 1000000 ))
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
[ "$FREED_MS" -gt 2000 ] || fail "$CASE: precondition: slot 1 freed ${FREED_MS} ms into the budget; at 2000 or under a second budget would also end under 8000 ms"
logs "slot 0 still held by a run after 6s" || fail "$CASE: no bounded wait notice for slot 0 (the slot-1 wait must end inside the budget)"
logs "deferred; every slot released" || fail "$CASE: did not defer"
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "$CASE: restarted without every slot"
[ "$ELAPSED_MS" -ge 5000 ] || fail "$CASE: budget ended ${ELAPSED_MS} ms after it started: under SLOT_WAIT - 1 (6 s budget)"
[ "$ELAPSED_MS" -le 8000 ] || fail "$CASE: budget ended ${ELAPSED_MS} ms after it started: both waits must share the 6 s SLOT_WAIT"
held 1 && fail "$CASE: slot 1 still held after the deferral"
touch "$W/release-0"; wait "$HOLDER"
echo "$CASE: one budget, ${ELAPSED_MS} ms (slot 1 freed at ${FREED_MS} ms): ok"

# Kill (SIGTERM and SIGKILL to the whole group, as a systemd stop) and defer
# while the roll holds slot 1 and waits for slot 0: every slot comes back.
for sig in TERM KILL defer; do
  CASE=probe-$sig
  ws "$CASE" research-agent
  if [ "$sig" = defer ]; then set_var "$W/roll" SLOT_WAIT 3; else set_var "$W/roll" SLOT_WAIT 30; fi
  hold_until "$FS/lock/agent.lock.1" "$W/release-1"; h1=$HOLDER
  bg_roll
  wait_log "waiting for slot 1"
  hold_until "$FS/lock/agent.lock.0" "$W/release-0"; h0=$HOLDER
  touch "$W/release-1"; wait "$h1"
  wait_log "waiting for slot 0"
  held 1 || fail "$CASE: precondition: the roll must hold slot 1 while it waits for slot 0"
  if [ "$sig" = defer ]; then
    wait "$ROLL"; RC=$?
    [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
    logs "deferred; every slot released" || fail "$CASE: did not defer"
  else
    kill -s "$sig" -- "-$ROLL" || fail "$CASE: could not signal the roll ($sig)"
    wait "$ROLL"; RC=$?
    [ "$RC" = "$(( 128 + $(kill -l "$sig") ))" ] || fail "$CASE: the roll did not end by $sig (rc=$RC)"
    logs "deferred" && fail "$CASE: the roll deferred instead of being stopped by $sig"
    for _ in $(seq 100); do held 1 || break; "$REALSLEEP" 0.05; done
  fi
  held 1 && fail "$CASE: slot 1 is still held after the roll ended ($sig)"
  [ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "$CASE: restarted"
  touch "$W/release-0"; wait "$h0"
  held 0 && fail "$CASE: slot 0 is still held"
  echo "$CASE: every slot released: ok"
done

# A long run holds slot 0 while a slot-only (pre-#52) server cycles short
# runs on slot 1: the roll waits for slot 0, then drains slot 1 and rolls.
CASE=drain-slots
ws "$CASE" research-agent
set_var "$W/roll" SLOT_WAIT 20
hold_until "$FS/lock/agent.lock.0" "$W/release-0"
start_server
bg_roll
wait_log "waiting for slot 0"
n0=$(admitted)
admitted_after "$n0" || fail "$CASE: the server must keep serving slot 1 while the roll waits for slot 0"
n1=$(admitted)
touch "$W/release-0"; wait "$HOLDER"
wait "$ROLL"; RC=$?
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
[ "$(calls "restart microvm@research-agent.service")" = 1 ] || fail "$CASE: did not drain and roll"
at_restart "0 held" && at_restart "1 held" || fail "$CASE: at the restart the roll must hold every slot: $(cat "$W/at-restart" 2>/dev/null)"
n2=$(admitted)
for _ in $(seq 100); do [ "$(admitted)" -gt "$n2" ] && break; "$REALSLEEP" 0.05; done
[ "$(admitted)" -gt "$n2" ] || fail "$CASE: the server admitted nothing after the roll released"
touch "$W/stop"; wait "$SERVER"
echo "$CASE: drained ($((n1 - n0)) more admission(s) during the wait): ok"

# ---- Two rolls at once: one roll lock --------------------------------------
#
# One switch that changes both guests starts both rolls together, and they
# share the slots. Probe-first alone lets them take the slots in different
# orders (each holds one slot waiting for the other's: zero capacity until a
# deadline, one roll deferred). A root-owned roll lock in the shared state
# dir, taken before the slots under the same SLOT_WAIT budget, serialises
# them: the second roll holds no slot until the first has released.

# two_ws <name>: workspace A (scraper, rolls: idle) in W/FS, and B
# (research-agent) in WB, pointed at A's slots and A's roll lock, as both
# instances share /home/jonathan/.cache/research-agent and
# /var/lib/research-vm-roll in production.
two_ws() {
  ws "$1-b" research-agent; WB=$W; local fsb=$FS
  ws "$1-a" scraper; WA=$W; FSA=$FS
  echo '{"status":"ok","open_sessions":0,"pending_artifacts":0}' > "$WA/health-pre"
  set_var "$WB/roll" LOCK_DIR "$FSA/lock"
  set_var "$WB/roll" ROLL_LOCK "$FSA/var/lib/research-vm-roll/roll.lock"
  # B's stub records the slots it holds at its restart: the shared ones.
  sed -i "s|$fsb/lock/|$FSA/lock/|g" "$WB/stubs/systemctl"
}
# as_a / as_b: point the helpers (W, INST) at one roll.
as_a() { W=$WA; INST=scraper; }
as_b() { W=$WB; INST=research-agent; }

# A waits for slot 1 (a run holds it); a call takes slot 0 meanwhile; B
# starts and must wait for A, not for slot 0. When the call on slot 0 ends,
# slot 0 must stay free for calls (B takes nothing); then A rolls, releases,
# and B rolls after it.
CASE=two-rolls
two_ws "$CASE"
set_var "$WA/roll" SLOT_WAIT 20
set_var "$WB/roll" SLOT_WAIT 20
as_a
hold_until "$FS/lock/agent.lock.1" "$WA/release-1"; h1=$HOLDER
bg_roll; RA=$ROLL
wait_log "waiting for slot 1"
hold_until "$FS/lock/agent.lock.0" "$WA/release-0"; h0=$HOLDER
as_b; bg_roll; RB=$ROLL
wait_log "waiting for"
touch "$WA/release-0"; wait "$h0"
"$REALSLEEP" 0.5
held 0 && fail "$CASE: slot 0 taken while the other roll still waits for slot 1 (the second roll must hold no slot until the first releases)"
as_b; logs "holding slot" && fail "$CASE: the second roll took a slot before the first released"
touch "$WA/release-1"; wait "$h1"
wait "$RA"; rca=$?
wait "$RB"; rcb=$?
[ "$rca" = 0 ] && [ "$rcb" = 0 ] || fail "$CASE: rc A=$rca B=$rcb"
as_a; [ "$(calls "restart microvm@scraper.service")" = 1 ] || fail "$CASE: the first roll (scraper) did not roll"
as_b; [ "$(calls "restart microvm@research-agent.service")" = 1 ] || fail "$CASE: the second roll (research-agent) did not roll after the first"
logs "waiting for the roll lock" || fail "$CASE: the second roll did not wait for the roll lock"
at_restart "0 held" && at_restart "1 held" || fail "$CASE: the second roll restarted without every slot: $(cat "$W/at-restart" 2>/dev/null)"
held 0 || held 1 && fail "$CASE: a slot is still held after both rolls"
echo "$CASE: the second roll waited for the first, holding no slot; both rolled: ok"

# The roll lock held past SLOT_WAIT: the second roll defers holding nothing.
CASE=roll-lock-wait
two_ws "$CASE"
set_var "$WA/roll" SLOT_WAIT 30
set_var "$WB/roll" SLOT_WAIT 2
as_a
hold_until "$FS/lock/agent.lock.1" "$WA/release-1"; h1=$HOLDER
bg_roll; RA=$ROLL
wait_log "waiting for slot 1"
as_b; run_roll
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
logs "roll lock still held by another roll after 2s" || fail "$CASE: no bounded roll-lock wait notice"
logs "deferred; every slot released" || fail "$CASE: did not defer"
logs "holding slot" && fail "$CASE: took a slot without the roll lock"
[ "$(calls "restart research-vm-roll-retry-research-agent.timer")" = 1 ] || fail "$CASE: retry timer not armed"
held 0 && fail "$CASE: slot 0 held while one roll waits for slot 1 and the other deferred"
as_a; kill -s TERM -- "-$RA"; wait "$RA"
touch "$WA/release-1"; wait "$h1"
echo "$CASE: deferred in ${ELAPSED}s holding nothing: ok"

# ---- The watchdogs re-check the roll right before restarting --------------
#
# A watchdog tick that passed its roll check before the roll set the marker
# probes the VM the roll is restarting: that probe fails, and the strike it
# adds (the third here) would queue a competing restart and spend the give-up
# budget. The check is made again where the restart is queued.
for inst in research-agent scraper; do
  CASE=hc-race-$inst
  ws "$CASE" "$inst"
  echo inactive > "$W/rollstate"
  echo 2 > "$FS/run/hc/fail-count"
  echo 0 > "$FS/run/hc/last-restart-epoch"
  # The probe fails because the roll marks and restarts the VM meanwhile.
  cat > "$W/stubs/ssh-keyscan" <<STUB
#!$BASH_BIN
echo "ssh-keyscan \$*" >> "$W/calls.log"
: > "$FS/run/research-agent/rolling"
: > "$FS/run/research-vm-roll/$inst/marked"
echo active > "$W/rollstate"
exit 1
STUB
  HC_ONLINE=1 hc
  grep -q '^ssh-keyscan' "$W/calls.log" || fail "$CASE: precondition: the watchdog did not probe"
  grep -q 'restart --no-block' "$W/calls.log" && fail "$CASE: the watchdog queued a restart while a drained roll ran"
  grep -q 'drained roll in progress' "$W/hc.log" || fail "$CASE: the watchdog did not name the roll it stood down for"
  [ "$(cat "$FS/run/hc/restart-burst-count" 2>/dev/null || echo 0)" = 0 ] || fail "$CASE: the give-up budget was spent"
  echo "$CASE: no competing restart: ok"
done

# ---- A roll of the OTHER VM does not silence this VM's watchdog -------------
#
# Both rolls write the one marker the MCP reads (/run/research-agent/rolling),
# and a roll unit is active while it waits for the roll lock. So with the
# scraper restarting, the research VM's watchdog saw a marker and its own roll
# unit active (waiting its turn) and stood down for a roll that was not
# restarting its VM. It stands down only for its own roll's mark
# (/run/research-vm-roll/<vm>/marked, root's).
for inst in research-agent scraper; do
  other=scraper; [ "$inst" = scraper ] && other=research-agent
  CASE=hc-other-roll-$inst
  ws "$CASE" "$inst"
  echo active > "$W/rollstate"      # this VM's roll: waiting for the roll lock
  mkdir -p "$FS/run/research-vm-roll/$other"
  : > "$FS/run/research-agent/rolling"
  : > "$FS/run/research-vm-roll/$other/marked"
  echo 2 > "$FS/run/hc/fail-count"
  echo 0 > "$FS/run/hc/last-restart-epoch"
  HC_ONLINE=1 hc
  grep -q 'drained roll in progress' "$W/hc.log" && fail "$CASE: the watchdog stood down for the $other roll"
  grep -q "restart --no-block microvm@$inst.service" "$W/calls.log" \
    || fail "$CASE: a VM failing its third probe was not restarted while the $other VM rolled"
  echo "$CASE: not silenced by the $other roll: ok"
done

# ---- The readiness probe is bounded as a whole ----------------------------
#
# ssh's ConnectTimeout covers the connection and the key exchange only. A
# guest that accepts and then hangs (authentication, the session) must not
# keep every slot and the marker past READY_TIMEOUT.
CASE=ready-ssh-hang
ws "$CASE" research-agent
set_var "$W/roll" READY_PROBE_S 2
cat > "$W/stubs/ssh" <<STUB
#!$BASH_BIN
echo "ssh \$*" >> "$W/calls.log"
exec $REALSLEEP 60
STUB
run_roll 40
grep -q '^ssh -F ' "$W/calls.log" || fail "$CASE: precondition: the readiness probe never reached the hanging ssh"
[ "$RC" = 1 ] || fail "$CASE: a guest whose ssh hangs must be given up on at READY_TIMEOUT (rc=1), got rc=$RC after ${ELAPSED}s"
[ "$ELAPSED" -le 15 ] || fail "$CASE: gave up after ${ELAPSED}s against a 4 s ceiling and a 2 s probe"
logs "released every slot and the marker" || fail "$CASE: no give-up notice"
held 0 || held 1 && fail "$CASE: a slot is still held"
marker && fail "$CASE: marker left"
echo "$CASE: gave up in ${ELAPSED}s: ok"

# ---- Back-to-back drains let the queued calls in first ---------------------
#
# `current` changes during a roll, so the same run rolls again. A call that
# queued behind the first roll (polling its slot every 1 s; the FIFO head
# tries every ~2 s) must get a slot before the second roll restarts the VM:
# a roll that re-took every slot the moment it gave them back would make it
# wait out both rolls' caps, past the 1800 s one roll is bounded to.
CASE=handoff
ws "$CASE" research-agent
set_var "$W/roll" SLOT_WAIT 20
set_var "$W/roll" HANDOFF_S 3
source_file "$FS/store-c" "$NEW"
cat > "$W/on-restart" <<STUB
if [ ! -e "$W/relinked" ]; then
  ln -sfn "$FS/store-c" "$FS/var/lib/microvms/research-agent/current"
  : > "$W/relinked"
  # The first restart holds every slot until the caller has failed to take
  # one (up to 3 s, inside READY_TIMEOUT): queued behind this drain.
  for _ in \$(seq 60); do [ -e "$W/queued" ] && break; "$REALSLEEP" 0.05; done
fi
STUB
bg_roll
for _ in $(seq 200); do marker && break; "$REALSLEEP" 0.05; done
marker || fail "$CASE: precondition: the first roll never marked"
# The queued call: polls slot 0 every 1 s, runs 0.3 s once it has it.
cat > "$W/caller.sh" <<STUB
until flock -n -x "$FS/lock/agent.lock.0" bash -c 'date +%s%N > "$W/admitted"; "$REALSLEEP" 0.3'; do
  : > "$W/queued"
  "$REALSLEEP" 1
done
STUB
bash "$W/caller.sh" &
caller=$!
wait "$ROLL"; RC=$?
for _ in $(seq 200); do kill -0 "$caller" 2>/dev/null || break; "$REALSLEEP" 0.05; done
kill "$caller" 2>/dev/null; wait "$caller" 2>/dev/null
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
[ "$(calls "restart microvm@research-agent.service")" = 2 ] || fail "$CASE: precondition: expected two rolls"
[ -e "$W/queued" ] || fail "$CASE: precondition: the call never queued behind the first drain"
[ -s "$W/admitted" ] || fail "$CASE: the queued call was never admitted"
second=$(sed -n 2p "$W/restart-times")
[ "$(cat "$W/admitted")" -lt "$second" ] \
  || fail "$CASE: the queued call got its slot only after the second roll's restart (the roll re-took every slot at once)"
echo "$CASE: the queued call ran between the two rolls: ok"

# The deadline ends inside the handoff: the roll defers. The roll lock was
# held by the last roll until under HANDOFF_S before the deadline; taking
# the freed slots at the deadline would cut the queued calls' turn short
# and make them wait out this roll too.
CASE=handoff-deadline
ws "$CASE" research-agent
set_var "$W/roll" SLOT_WAIT 3
set_var "$W/roll" HANDOFF_S 5
# The last roll: holds the roll lock, and gives the slots back (`released`)
# just before it lets the lock go, as release_all does.
flock -x "$FS/var/lib/research-vm-roll/roll.lock" bash -c "touch '$W/release-lock.held'; until [ -e '$W/release-lock' ]; do '$REALSLEEP' 0.05; done; date +%s > '$FS/var/lib/research-vm-roll/released'" &
h=$!
for _ in $(seq 100); do [ -e "$W/release-lock.held" ] && break; "$REALSLEEP" 0.05; done
[ -e "$W/release-lock.held" ] || fail "$CASE: precondition: could not hold the roll lock"
bg_roll
wait_log "waiting for the roll lock"
touch "$W/release-lock"; wait "$h"
wait "$ROLL"; RC=$?
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
logs "queued calls take them first" || fail "$CASE: precondition: no handoff wait"
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "$CASE: took the slots and restarted when the deadline ended the handoff"
logs "deferred; every slot released" || fail "$CASE: did not defer"
logs "the roll lock and the handoff took 3s" || fail "$CASE: the deferral does not say why"
held 0 || held 1 && fail "$CASE: a slot is still held"
echo "$CASE: deferred at the deadline, inside the handoff: ok"

# ---- The marker covers every phase that holds the slots -------------------
#
# Queued research() calls extend their slot wait only while
# /run/research-agent/rolling exists. The scraper's quiet wait holds every
# slot too: unmarked, a call whose 1800 s ran out meanwhile would fail
# "research backend busy" against a roll. Marked from the moment every slot
# is held; a deferral clears it.
CASE=quiet-marked
ws "$CASE" scraper
set_var "$W/roll" QUIET 3
echo '{"status":"ok","open_sessions":1,"pending_artifacts":0}' > "$W/health-pre"
bg_roll
wait_log "holding slot 1"
logs "deferred" && fail "$CASE: precondition: deferred before the quiet wait was observed"
marker || fail "$CASE: every slot held in the quiet wait, and no marker for the queued calls"
[ -e "$FS/run/research-vm-roll/scraper/marked" ] || fail "$CASE: no per-VM mark while the slots are held"
wait "$ROLL"; RC=$?
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
logs "deferred; every slot released" || fail "$CASE: precondition: did not defer"
marker && fail "$CASE: marker left after the deferral"
[ -e "$FS/run/research-vm-roll/scraper/marked" ] && fail "$CASE: per-VM mark left after the deferral"
held 0 || held 1 && fail "$CASE: a slot is still held"
echo "$CASE: marked through the quiet wait, cleared at the deferral: ok"

# ---- A VM stopped while the roll waited stays stopped ----------------------
CASE=stopped-meanwhile
ws "$CASE" research-agent
set_var "$W/roll" SLOT_WAIT 20
hold_until "$FS/lock/agent.lock.1" "$W/release-1"
bg_roll
wait_log "waiting for slot 1"
echo inactive > "$W/vmstate"      # an operator's `systemctl stop`
touch "$W/release-1"; wait "$HOLDER"
wait "$ROLL"; RC=$?
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "$CASE: started a VM an operator stopped during the slot wait"
logs "not needed: microvm@research-agent is inactive" || fail "$CASE: no notice naming the stopped VM"
marker && fail "$CASE: marker left"
held 0 || held 1 && fail "$CASE: a slot is still held"
echo "$CASE: left stopped, slots and marker released: ok"

# ---- Readiness is the new guest's only once the restart job is done --------
#
# A stop that hangs past the restart's timeout: the unit is still
# deactivating and the OLD guest still answers. That is not ready.
CASE=ready-old-guest
ws "$CASE" research-agent
cat > "$W/on-restart" <<STUB
echo deactivating > "$W/vmstate"
: > "$W/up"
exec "$REALSLEEP" 30 >/dev/null 2>&1
STUB
run_roll 40
[ "$RC" = 1 ] || fail "$CASE: the old guest answering during a hung restart was taken as ready (rc=$RC)"
logs ": ready" && fail "$CASE: logged ready while the restart job still ran"
held 0 || held 1 && fail "$CASE: a slot is still held"
echo "$CASE: gave up at the ceiling, not ready on the old guest: ok"

# ---- The research VM rolls after a scraper that answers --------------------
#
# `booted` names the scraper's new code from its START: a scraper roll that
# booted it and then gave up unready leaves the source check satisfied.
CASE=a-scraper-unready
ws "$CASE" research-agent
echo unreachable > "$W/health-pre"
run_roll
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
[ "$(calls "restart microvm@research-agent.service")" = 0 ] || fail "$CASE: rolled the research VM while the scraper's /health was down"
logs "its /health is not ok; the research VM rolls after it is ready" || fail "$CASE: no deferral naming the scraper's health"
logs "holding slot" && fail "$CASE: took a slot for a roll the scraper's health forbids"
echo "$CASE: deferred until the scraper answers: ok"
