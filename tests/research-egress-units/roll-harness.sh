# The cases of the drained roll that predate its three runner links (see
# roll-next.sh for those): drain, deferral, order, markers, watchdogs.
set -uo pipefail
# shellcheck source=/dev/null
. "${rollLib:-$(dirname "$0")/roll-lib.sh}"

# ---- F6: a VM start during a roll that does not come back -----------------

# The guest never answers (its unit is up): the roll keeps every slot and the
# marker (the watchdog skips meanwhile) until readyTimeoutSeconds, then gives
# both back, notifies and exits 1; from then on the watchdog's own probe
# counts.
ws f6-mute research-agent
echo mute > "$W/restart-plan"
set_var "$W/roll" READY_TIMEOUT 8
timeout 30 bash "$W/roll" "$INST" > "$W/out.log" 2>&1 &
pid=$!
for _ in $(seq 100); do marker && break; "$REALSLEEP" 0.05; done
"$REALSLEEP" 1
marker || fail "f6-mute: no marker while the roll waits"
held 0 && held 1 || fail "f6-mute: the roll must hold every slot while within its ceiling"
echo active > "$W/rollstate"
hc
grep -q 'drained roll in progress' "$W/hc.log" || fail "f6-mute: the watchdog probed during the roll"
grep -q 'restart --no-block' "$W/calls.log" && fail "f6-mute: the watchdog restarted the VM during the roll"
wait "$pid"
RC=$?
gave_up=$(date +%s%N)
[ "$RC" = 1 ] || fail "f6-mute: a roll past its ceiling must exit 1, got rc=$RC"
# Not before the ceiling (#444 AF1RG): the roll holds every slot and the
# marker for READY_TIMEOUT (8 s) after its restart. It counts whole seconds
# from just before the restart, so it gives up 7 s after it at the earliest;
# 6.5 s leaves the restart stub's own latency room. A roll giving up at
# half the ceiling (4-5 s) fails here.
held_ms=$(( (gave_up - $(head -n 1 "$W/restart-times")) / 1000000 ))
[ "$held_ms" -ge 6500 ] || fail "f6-mute: gave up ${held_ms} ms after the restart, before its 8 s ceiling"
marker && fail "f6-mute: marker left after the roll gave up"
held 0 || held 1 && fail "f6-mute: a slot is still held after the roll gave up"
logs "released every slot and the marker" || fail "f6-mute: no give-up notice"
[ -s "$FS/run/notify/roll-research-agent" ] || fail "f6-mute: no notification written"
[ "$(starts)" = 1 ] || fail "f6-mute: the roll restarted the VM $(starts) times"
echo "f6-mute: held every slot ${held_ms} ms after the restart"
echo inactive > "$W/rollstate"
echo 0 > "$FS/run/hc/fail-count"
: > "$W/hc.log"
HC_ONLINE=1 hc
grep -q 'drained roll in progress' "$W/hc.log" && fail "f6-mute: the watchdog stood down for a roll that ended"
[ "$(cat "$FS/run/hc/fail-count")" = 1 ] || fail "f6-mute: after the roll the dead probe must count: $(cat "$FS/run/hc/fail-count")"
echo "f6-mute: rc=1 at the ceiling; watchdog skipped during, counts after: ok"

# A start that fails: the roll does not retry it (microvm@'s Restart= and
# the watchdog own recovery): every slot and the marker back, notify, exit 1
# at once; the watchdog then restarts the failed VM.
ws f6-dead research-agent
echo fail > "$W/restart-plan"
run_roll
[ "$RC" = 1 ] || fail "f6-dead: a failed start must exit 1, got rc=$RC"
[ "$ELAPSED" -le 3 ] || fail "f6-dead: took ${ELAPSED}s to hand a failed VM over"
marker && fail "f6-dead: marker left after the roll gave up"
held 0 || held 1 && fail "f6-dead: a slot is still held after the roll gave up"
[ -s "$FS/run/notify/roll-research-agent" ] || fail "f6-dead: no notification written"
[ "$(starts)" = 1 ] || fail "f6-dead: the roll started the VM again ($(starts) starts)"
[ "$(calls "reset-failed microvm@research-agent.service")" = 0 ] || fail "f6-dead: the roll reset-failed the VM"
echo failed > "$W/rollstate"
: > "$W/hc.log"
hc
grep -q 'unit is failed; restarting' "$W/hc.log" || fail "f6-dead: after the roll gave up the watchdog must restart the failed VM"
grep -q 'restart --no-block microvm@research-agent.service' "$W/calls.log" || fail "f6-dead: watchdog issued no restart"
echo "f6-dead: rc=1 at once, no retry by the roll; the watchdog restarted it: ok"

# The unit's own Restart= retries a start: activating for a while, then up.
# The roll waits it out and completes.
CASE=f6-autorestart
ws "$CASE" research-agent
echo slow > "$W/restart-plan"
bg_roll
for _ in $(seq 200); do [ "$(starts)" -ge 1 ] && break; "$REALSLEEP" 0.05; done
"$REALSLEEP" 1
echo active > "$W/vmstate"; : > "$W/up"
wait "$ROLL"; RC=$?
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
[ "$(starts)" = 1 ] || fail "$CASE: expected 1 start, got $(starts)"
logs ": ready" && logs ": released" || fail "$CASE: not ready/released"
marker && fail "$CASE: marker left"
echo "$CASE: waited for the unit's own restart: ok"

# The scraper instance takes the same path (its readiness is /health).
ws f6-scraper scraper
echo fail > "$W/restart-plan"
echo '{"status":"ok","open_sessions":0,"pending_artifacts":0}' > "$W/health-pre"
run_roll
[ "$RC" = 1 ] || fail "f6-scraper: rc=$RC"
[ "$ELAPSED" -le 3 ] || fail "f6-scraper: took ${ELAPSED}s to hand a failed VM over"
[ "$(calls "reset-failed microvm@scraper.service")" = 0 ] || fail "f6-scraper: the roll reset-failed the VM"
marker && fail "f6-scraper: marker left"
echo "f6-scraper: rc=1 in ${ELAPSED}s: ok"

# The scraper's readiness is /health ok, and its give-up hands the VM to its
# watchdog (#444 AF1Q0): a scraper whose sshd answers and whose /health
# stays down must be restarted by that watchdog, as the give-up says.
CASE=giveup-health-watchdog
ws "$CASE" scraper
echo '{"status":"ok","open_sessions":0,"pending_artifacts":0}' > "$W/health-pre"
echo unreachable > "$W/health-post"
run_roll
[ "$RC" = 1 ] || fail "$CASE: precondition: the roll did not give up (rc=$RC)"
logs "not ready 4s after a drained restart; released every slot and the marker, its watchdog takes over" \
  || fail "$CASE: precondition: no give-up handing the scraper to its watchdog"
echo inactive > "$W/rollstate"
echo 0 > "$FS/run/hc/fail-count"; echo 0 > "$FS/run/hc/last-restart-epoch"
for _ in 1 2 3; do hc; done
[ "$(grep -c '^ssh-keyscan' "$W/calls.log")" = 3 ] || fail "$CASE: precondition: the watchdog did not probe sshd every tick"
grep -q 'restart --no-block microvm@scraper.service' "$W/calls.log" \
  || fail "$CASE: the watchdog left a scraper with sshd up and /health down alone ($(cat "$FS/run/hc/fail-count") strikes): the give-up's handover is void"
# Control: /health ok, no strike.
echo '{"status":"ok","open_sessions":0,"pending_artifacts":0}' > "$W/health-post"
echo 0 > "$FS/run/hc/fail-count"; : > "$W/calls.log"
hc
[ "$(cat "$FS/run/hc/fail-count")" = 0 ] || fail "$CASE: a scraper answering sshd and /health ok was struck"
echo "$CASE: the watchdog restarts a scraper whose /health is down: ok"

# ---- F7: a scraper whose health is broken; the per-cycle slot bound -------

# Unreachable for the whole cap, never busy: idleness unobservable with every
# slot held, so it rolls anyway (once) instead of deferring forever.
ws f7-unreachable scraper
echo unreachable > "$W/health-pre"
run_roll
[ "$RC" = 0 ] || fail "f7-unreachable: rc=$RC"
[ "$(starts)" = 1 ] || fail "f7-unreachable: expected one restart"
[ "$(calls "restart research-vm-roll-retry")" = 0 ] || fail "f7-unreachable: deferred instead of rolling"
logs "rolling anyway" && logs ": released" || fail "f7-unreachable: no roll-anyway / release"
marker && fail "f7-unreachable: marker left"
echo "f7-unreachable: rolled after the cap: ok"

# Malformed counters: the same.
ws f7-malformed scraper
echo '{"status":"ok","open_sessions":"x","pending_artifacts":0}' > "$W/health-pre"
run_roll
[ "$RC" = 0 ] || fail "f7-malformed: rc=$RC"
[ "$(starts)" = 1 ] || fail "f7-malformed: expected one restart"
[ "$(calls "restart research-vm-roll-retry")" = 0 ] || fail "f7-malformed: deferred instead of rolling"
logs "rolling anyway" || fail "f7-malformed: no roll-anyway"
echo "f7-malformed: rolled after the cap: ok"

# Busy keeps deferring: no restart, every slot back, retry armed, within the cap.
ws f7-busy scraper
echo '{"status":"ok","open_sessions":1,"pending_artifacts":0}' > "$W/health-pre"
run_roll
[ "$RC" = 0 ] || fail "f7-busy: rc=$RC"
[ "$(starts)" = 0 ] || fail "f7-busy: restarted a busy scraper"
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
[ "$(starts)" = 0 ] || fail "f7-busy-then-bad: restarted over pending artifacts"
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
[ "$(starts)" = 0 ] || fail "slot-wait: restarted without every slot"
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
[ "$(starts)" = 0 ] || fail "a-gated: rolled the research VM ahead of the scraper"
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
[ "$(starts)" = 0 ] || fail "a-unreadable: rolled on an unreadable scraper source"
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
[ "$(starts)" = 0 ] || fail "a-recheck: rolled after the scraper went back to OLD"
logs "the scraper still runs $OLD, not $NEW" || fail "a-recheck: no deferral at the held-slots check"
held 0 || held 1 && fail "a-recheck: a slot is still held"
echo "a-recheck: deferred with every slot held: ok"

# The scraper at NEW: the research roll goes (f6-recover rolls the same way).
ws a-reached research-agent
run_roll
[ "$RC" = 0 ] || fail "a-reached: rc=$RC"
[ "$(starts)" = 1 ] || fail "a-reached: did not roll with the scraper at NEW"
logs "$GATE_MSG" && fail "a-reached: deferred although the scraper runs NEW"
echo "a-reached: rolled: ok"

# Every scraper roll run that ends starts the research roll: after a roll,
# and on a run that finds nothing to do.
ws a-kick scraper
echo '{"status":"ok","open_sessions":0,"pending_artifacts":0}' > "$W/health-pre"
run_roll
[ "$RC" = 0 ] || fail "a-kick: rc=$RC"
[ "$(starts)" = 1 ] || fail "a-kick: precondition: the scraper must roll"
grep -qx "systemctl start --no-block research-vm-roll@research-agent.service" "$W/calls.log" \
  || fail "a-kick: the scraper's roll did not start the research roll"
# Only once the scraper runs what it will run (#444 AF1RP): after its own
# restart and the /health probe that found it ready, never before.
kick=$(grep -nx "systemctl start --no-block research-vm-roll@research-agent.service" "$W/calls.log" | head -n 1 | cut -d: -f1)
restart=$(grep -nx "systemctl try-restart microvm@scraper.service" "$W/calls.log" | tail -n 1 | cut -d: -f1)
last_probe=$(grep -n '^curl ' "$W/calls.log" | tail -n 1 | cut -d: -f1)
[ "$kick" -gt "$restart" ] && [ "$kick" -gt "$last_probe" ] \
  || fail "a-kick: the scraper started the research roll (calls.log line $kick) before its own roll was done (restart at $restart, last /health probe at $last_probe)"
ws a-kick-idle scraper
ln -sfn "$FS/store-a" "$FS/var/lib/microvms/scraper/current"
ln -sfn "$FS/store-a" "$FS/var/lib/microvms/scraper/booted"
run_roll
[ "$RC" = 0 ] || fail "a-kick-idle: rc=$RC"
logs "not needed: next == current == booted" || fail "a-kick-idle: precondition: nothing to roll"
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
[ "$(starts)" = 0 ] || fail "$CASE: rolled while a run held slot 1"
touch "$W/release-1"; wait "$HOLDER"
wait "$ROLL"; RC=$?
touch "$W/stop"; wait "$SERVER"
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
[ "$(starts)" = 1 ] || fail "$CASE: did not drain and roll once slot 1 was free"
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
[ "$(starts)" = 0 ] || fail "$CASE: rolled while a run held slot 0"
touch "$W/release-0"; wait "$h0"
wait "$ROLL"; RC=$?
[ "$RC" = 0 ] || fail "$CASE: rc=$RC"
[ "$(starts)" = 1 ] || fail "$CASE: did not roll"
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
[ "$(starts)" = 0 ] || fail "$CASE: restarted without every slot"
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
  [ "$(starts)" = 0 ] || fail "$CASE: restarted"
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
[ "$(starts)" = 1 ] || fail "$CASE: did not drain and roll"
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
as_a; [ "$(starts)" = 1 ] || fail "$CASE: the first roll (scraper) did not roll"
as_b; [ "$(starts)" = 1 ] || fail "$CASE: the second roll (research-agent) did not roll after the first"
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
# A switch stages a new `next` during a roll, so the same run rolls again. A call that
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
  ln -sfn "$FS/store-c" "$FS/var/lib/microvms/research-agent/next"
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
[ "$(starts)" = 2 ] || fail "$CASE: precondition: expected two rolls"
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
[ "$(starts)" = 0 ] || fail "$CASE: took the slots and restarted when the deadline ended the handoff"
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
# is held; a deferral clears it. The roll logs "holding slot 1" before it
# marks, so the case waits for the marker itself: on a loaded builder (here
# mktemp, the marker's first step, slowed by 0.5 s) that line comes well
# before it.
CASE=quiet-marked
ws "$CASE" scraper
set_var "$W/roll" QUIET 3
echo '{"status":"ok","open_sessions":1,"pending_artifacts":0}' > "$W/health-pre"
printf '#!%s\n"%s" 0.5\nexec "%s" "$@"\n' "$BASH_BIN" "$REALSLEEP" "$(command -v mktemp)" > "$W/stubs/mktemp"
chmod +x "$W/stubs/mktemp"
bg_roll
wait_marker
logs "deferred" && fail "$CASE: precondition: deferred before the quiet wait was observed"
held 0 && held 1 || fail "$CASE: precondition: marked without holding every slot"
logs "holding slot 1" || fail "$CASE: precondition: marked before the drain"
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
[ "$(starts)" = 0 ] || fail "$CASE: started a VM an operator stopped during the slot wait"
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
[ "$(starts)" = 0 ] || fail "$CASE: rolled the research VM while the scraper's /health was down"
logs "its /health is not ok; the research VM rolls after it is ready" || fail "$CASE: no deferral naming the scraper's health"
logs "holding slot" && fail "$CASE: took a slot for a roll the scraper's health forbids"
echo "$CASE: deferred until the scraper answers: ok"
