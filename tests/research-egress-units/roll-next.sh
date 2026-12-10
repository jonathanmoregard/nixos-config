# The roll's three runner links (research-vm-roll.nix, header): every switch
# stages `next` (install-microvm-<vm>, the installer); only the roll moves
# `current` to it, once, holding every slot, after its checks; `booted` is
# what the VM runs, and every start boots `current`. And the marker's
# invariant: it exists only while a live roll holds the roll lock.
#
# Each case runs alone with ONLY="<case> ..." (for a red run against an
# older roll script); default: all of them.
set -uo pipefail
# shellcheck source=/dev/null
. "${rollLib:-$(dirname "$0")/roll-lib.sh}"
want() { [ -z "${ONLY:-}" ] || [[ " $ONLY " == *" $1 "* ]]; }

C=/nix/store/cccccccccccccccccccccccccccccccc-research-agent-src

# runner <dir> <source> [bootable]: a runner dir naming <source> as its
# /workspace share; with `bootable`, it has bin/microvm-run (what microvm@'s
# ConditionPathExists and the installer's seed check look for).
runner() {
  source_file "$1" "$2"
  if [ "${3:-}" = bootable ]; then
    mkdir -p "$1/bin"
    : > "$1/bin/microvm-run"
  fi
}
# promoted: current at store-a too, not booted yet (a roll moved it and its
# restart did not complete): pending in the roll of every version. The marker
# and stop cases start here; their runner links are not what they test.
promoted() { ln -sfn "$FS/store-a" "$FS/var/lib/microvms/$INST/current"; }
timer_arms() { calls "restart --no-block research-vm-roll-retry-$INST.timer"; }
retry_arms() { calls "restart research-vm-roll-retry-$INST.timer"; }

# ---- The harness's own clean-up ---------------------------------------------
# A failed case's stop_jobs must free every slot: a holder `flock F sleep 30 &`
# is flock(1) with sleep its child, holding the same lock.
CASE=stop-jobs-holder
if want "$CASE"; then
  ws "$CASE" research-agent
  flock "$FS/lock/agent.lock.1" "$REALSLEEP" 30 &
  for _ in $(seq 100); do held 1 && break; "$REALSLEEP" 0.05; done
  held 1 || fail "$CASE: precondition: the holder did not take slot 1"
  stop_jobs
  held 1 && fail "$CASE: slot 1 still locked after stop_jobs (the holder's child kept it)"
  echo "$CASE: slot 1 free after stop_jobs: ok"
fi

# ---- Only the roll moves `current`, and boots what it checked -------------
# A switch re-links `next` while the roll waits for its guest (#444 tVbH: the
# runner the scraper check passed must be the one restarted). The roll boots
# the runner it read and checked, T (store-a); the next pass sees the newly
# staged runner, which the scraper does not run, and defers on it.
CASE=next-relink-ready
if want "$CASE"; then
  ws "$CASE" research-agent
  runner "$FS/store-c" "$C"
  echo "ln -sfn '$FS/store-c' '$FS/var/lib/microvms/research-agent/next'" > "$W/on-restart"
  run_roll
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
  [ "$(starts)" = 1 ] || fail "$CASE: expected one restart, got $(starts)"
  [ "$(link booted)" = "$FS/store-a" ] \
    || fail "$CASE: booted $(link booted): the roll must boot the runner it checked (store-a), not one staged during its restart"
  [ "$(link current)" = "$FS/store-a" ] || fail "$CASE: current $(link current), want the checked store-a"
  [ "$(link next)" = "$FS/store-c" ] || fail "$CASE: next $(link next) was moved by the roll"
  logs "the scraper still runs $NEW, not $C; the research VM rolls after it" \
    || fail "$CASE: the next pass did not check the newly staged runner against the scraper"
  [ "$(retry_arms)" = 1 ] || fail "$CASE: the deferral did not arm the retry timer"
  marker && fail "$CASE: marker left"
  held 0 || held 1 && fail "$CASE: a slot is still held"
  echo "$CASE: booted the checked runner, deferred on the one staged meanwhile: ok"
fi

# The same for the scraper (no order to wait for): the second pass rolls again,
# onto the runner staged during the first restart.
CASE=next-relink-ready-scraper
if want "$CASE"; then
  ws "$CASE" scraper
  echo '{"status":"ok","open_sessions":0,"pending_artifacts":0}' > "$W/health-pre"
  runner "$FS/store-c" "$C/scraper"
  # Rolling again at once (the handoff to queued calls has its own case).
  set_var "$W/roll" HANDOFF_S 0
  echo "[ -e '$W/relinked' ] || { ln -sfn '$FS/store-c' '$FS/var/lib/microvms/scraper/next'; : > '$W/relinked'; }" > "$W/on-restart"
  run_roll
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
  [ "$(starts)" = 2 ] || fail "$CASE: expected two restarts (store-a, then store-c), got $(starts)"
  [ "$(link booted)" = "$FS/store-c" ] && [ "$(link current)" = "$FS/store-c" ] \
    || fail "$CASE: booted $(link booted) current $(link current), want store-c for both"
  [ "$(retry_arms)" = 0 ] || fail "$CASE: deferred instead of rolling again"
  echo "$CASE: rolled twice, onto the runner staged meanwhile: ok"
fi

# A switch after the roll's last look (#444 AEVvA): the installer re-links
# `next` as the roll ends. The roll cannot see it, so the installer arms the
# retry timer; a start of the roll unit while it runs is a no-op.
CASE=late-next
if want "$CASE"; then
  ws "$CASE" research-agent
  [ -s "$W/install" ] || fail "$CASE: precondition: no installer (env install)"
  runner "$FS/store-c" "$NEW" bootable
  realrm=$(command -v rm)
  cat > "$W/stubs/rm" <<STUB
#!$BASH_BIN
case "\$*" in *pending-since*)
  [ -e "$W/relinked" ] || { : > "$W/relinked"; bash "$W/install" research-agent "$FS/store-c" "$FS/toplevel-c" >> "$W/install.log" 2>&1; } ;;
esac
exec "$realrm" "\$@"
STUB
  chmod +x "$W/stubs/rm"
  run_roll
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
  [ -e "$W/relinked" ] || fail "$CASE: precondition: the roll never reached its last step"
  [ "$(link booted)" = "$FS/store-a" ] || fail "$CASE: booted $(link booted), want store-a"
  [ "$(link next)" = "$FS/store-c" ] || fail "$CASE: precondition: the installer did not stage store-c"
  [ "$(timer_arms)" = 1 ] || fail "$CASE: a runner staged after the roll's last check armed no retry: $(cat "$W/calls.log")"
  echo "$CASE: the installer armed the retry for the runner the roll could not see: ok"
fi

# ---- The marker exists only while a live roll holds the roll lock ----------
# SIGTERM (systemctl stop) right after mark()'s rename, before the per-VM
# mark is written (#444 AEVu-): the roll's own exit must remove the marker.
CASE=mark-interrupted
if want "$CASE"; then
  ws "$CASE" research-agent
  promoted
  realmv=$(command -v mv)
  cat > "$W/stubs/mv" <<STUB
#!$BASH_BIN
"$realmv" "\$@"; rc=\$?
case "\$*" in *"/run/research-agent/rolling"*) kill -TERM \$PPID ;; esac
exit \$rc
STUB
  chmod +x "$W/stubs/mv"
  run_roll
  [ "$RC" = 143 ] || fail "$CASE: precondition: the roll did not end by SIGTERM at its mark (rc=$RC)"
  marker && fail "$CASE: the stopped roll left the marker (queued calls wait up to 3600 s on it)"
  held 0 || held 1 && fail "$CASE: a slot is still held"
  echo "$CASE: marker removed by the stopped roll itself: ok"
fi

# A scraper roll SIGKILLed while marked (no EXIT trap): its slots and the
# roll lock go with it, the marker stays. The research roll takes the lock
# and marks; the killed unit's ExecStopPost backstop then runs, mid-restart
# (#444 AEVvD): the live roll's marker must survive it. And with no live
# roll, the same backstop removes a killed roll's marker.
CASE=killed-backstop
if want "$CASE"; then
  two_ws "$CASE"
  as_b; FS=$FSB; promoted; as_a; FS=$FSA; promoted
  [ -s "$WA/backstop" ] || fail "$CASE: precondition: no backstop (env backstop)"
  set_var "$WB/roll" MARKER "$FSA/run/research-agent/rolling"
  set_var "$WA/roll" QUIET 60
  echo '{"status":"ok","open_sessions":1,"pending_artifacts":0}' > "$WA/health-pre"
  as_a; FS=$FSA; bg_roll; RA=$ROLL
  wait_marker
  kill -KILL -- "-$RA"; wait "$RA" 2>/dev/null
  marker || fail "$CASE: precondition: the killed roll left no marker"
  cat > "$WB/on-restart" <<STUB
[ -e "$FSA/run/research-agent/rolling" ] && echo yes > "$WB/before" || echo no > "$WB/before"
bash "$WA/backstop" scraper; echo \$? > "$WB/backstop-rc"
[ -e "$FSA/run/research-agent/rolling" ] && echo yes > "$WB/after" || echo no > "$WB/after"
STUB
  as_b; run_roll
  [ "$RC" = 0 ] || fail "$CASE: the research roll: rc=$RC"
  [ "$(cat "$WB/before")" = yes ] || fail "$CASE: precondition: the research roll was not marked at its restart"
  [ "$(cat "$WB/after")" = yes ] \
    || fail "$CASE: the killed scraper roll's backstop removed the marker of the live research roll"
  # ExecStopPost: a non-zero exit fails the unit (a switch reports it
  # failed) though sparing the marker is the backstop working.
  [ "$(cat "$WB/backstop-rc")" = 0 ] \
    || fail "$CASE: the backstop exited $(cat "$WB/backstop-rc") with a live roll holding the lock (fails its unit)"
  as_a; FS=$FSA
  marker && fail "$CASE: marker left after the research roll"
  # No live roll: the killed roll's backstop removes its marker.
  : > "$WA/out.log"
  bg_roll; RA=$ROLL
  wait_marker
  kill -KILL -- "-$RA"; wait "$RA" 2>/dev/null
  marker || fail "$CASE: precondition: the second killed roll left no marker"
  bash "$WA/backstop" scraper || fail "$CASE: the backstop exited $? with no live roll"
  marker && fail "$CASE: with no live roll, the backstop left a killed roll's marker"
  echo "$CASE: the backstop spares a live roll's marker and clears a dead one's: ok"
fi

# A roll killed while it waits for the roll lock never touches the marker of
# the roll that holds it.
CASE=killed-waiting
if want "$CASE"; then
  two_ws "$CASE"
  as_b; FS=$FSB; promoted; as_a; FS=$FSA; promoted
  set_var "$WB/roll" MARKER "$FSA/run/research-agent/rolling"
  set_var "$WA/roll" QUIET 60
  set_var "$WB/roll" SLOT_WAIT 60
  echo '{"status":"ok","open_sessions":1,"pending_artifacts":0}' > "$WA/health-pre"
  as_a; FS=$FSA; bg_roll; RA=$ROLL
  wait_marker
  as_b; bg_roll; RB=$ROLL
  wait_log "waiting for the roll lock"
  kill -TERM -- "-$RB"; wait "$RB" 2>/dev/null
  [ -s "$WB/backstop" ] && bash "$WB/backstop" research-agent
  as_a; FS=$FSA
  marker || fail "$CASE: a roll stopped while waiting for the lock removed the marker of the roll holding it"
  kill -TERM -- "-$RA"; wait "$RA" 2>/dev/null
  marker && fail "$CASE: the stopped lock holder left its marker"
  echo "$CASE: the waiting roll left the holder's marker alone: ok"
fi

# ---- An operator's stop is honoured after the restart too ------------------
# Stopped while the roll waits for the guest (#444 review body): no further
# start, every slot and the marker back, exit 0.
CASE=operator-stop-ready
if want "$CASE"; then
  ws "$CASE" research-agent
  promoted
  set_var "$W/roll" READY_TIMEOUT 8
  printf '#!%s\necho "ssh $*" >> "%s/calls.log"\n[ -e "%s/ready-ok" ] || exit 255\n' "$BASH_BIN" "$W" "$W" > "$W/stubs/ssh"
  bg_roll
  for _ in $(seq 200); do [ "$(starts)" -ge 1 ] && break; "$REALSLEEP" 0.05; done
  [ "$(starts)" -ge 1 ] || fail "$CASE: precondition: the roll never restarted the VM"
  "$REALSLEEP" 0.3
  echo inactive > "$W/vmstate"            # the operator's `systemctl stop`
  echo "systemctl stop microvm@research-agent.service (operator)" >> "$W/calls.log"
  "$REALSLEEP" 2.5
  : > "$W/ready-ok"
  wait "$ROLL"; RC=$?
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
  [ "$(starts)" = 1 ] || fail "$CASE: the roll started the VM again after an operator stopped it ($(starts) starts)"
  [ "$(cat "$W/vmstate")" = inactive ] || fail "$CASE: the stopped VM is $(cat "$W/vmstate")"
  marker && fail "$CASE: marker left"
  held 0 || held 1 && fail "$CASE: a slot is still held"
  echo "$CASE: left stopped, nothing restarted: ok"
fi

# Stopped between the roll's last check and its restart: the restart is a
# try-restart, which leaves a stopped unit stopped.
CASE=operator-stop-before-restart
if want "$CASE"; then
  ws "$CASE" research-agent
  promoted
  realtimeout=$(command -v timeout)
  cat > "$W/stubs/timeout" <<STUB
#!$BASH_BIN
case "\$*" in *"microvm@research-agent.service"*)
  if [ ! -e "$W/stopped" ]; then
    : > "$W/stopped"; echo inactive > "$W/vmstate"
    echo "systemctl stop microvm@research-agent.service (operator)" >> "$W/calls.log"
  fi ;;
esac
exec "$realtimeout" "\$@"
STUB
  chmod +x "$W/stubs/timeout"
  run_roll
  [ -e "$W/stopped" ] || fail "$CASE: precondition: the roll never reached its restart"
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
  [ "$(cat "$W/vmstate")" = inactive ] && [ ! -e "$W/up" ] \
    || fail "$CASE: the roll started a VM an operator stopped just before its restart ($(cat "$W/vmstate"))"
  marker && fail "$CASE: marker left"
  held 0 || held 1 && fail "$CASE: a slot is still held"
  echo "$CASE: left stopped: ok"
fi

# ---- Starts outside the roll ------------------------------------------------
# A VM starting or stopping outside the roll (a host boot, a watchdog
# restart) with a change pending: defer and retry, never drop the change.
CASE=activating-defers
if want "$CASE"; then
  ws "$CASE" research-agent
  echo activating > "$W/vmstate"
  run_roll
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
  [ "$(starts)" = 0 ] || fail "$CASE: restarted a VM that is starting"
  [ "$(link current)" = "$FS/store-b" ] || fail "$CASE: current moved to $(link current) without a roll"
  [ "$(retry_arms)" = 1 ] || fail "$CASE: a pending change was dropped: no retry armed"
  logs "holding slot" && fail "$CASE: took a slot for a VM that is starting"
  echo "$CASE: deferred, retry armed: ok"
fi

# Stopped with a change pending: nothing to drain. `current` stays: the next
# start boots it, and the roll runs after that start (the path unit).
CASE=inactive-pending
if want "$CASE"; then
  ws "$CASE" research-agent
  echo inactive > "$W/vmstate"
  run_roll
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
  [ "$(starts)" = 0 ] || fail "$CASE: started a stopped VM"
  [ "$(link current)" = "$FS/store-b" ] || fail "$CASE: current moved to $(link current) without a roll"
  echo "$CASE: left alone, current unchanged: ok"
fi

# A start that fails: no retry of its own (the watchdog owns recovery):
# every slot and the marker back, notify, exit 1.
CASE=failed-start
if want "$CASE"; then
  ws "$CASE" research-agent
  promoted
  echo fail > "$W/restart-plan"
  run_roll
  [ "$RC" = 1 ] || fail "$CASE: rc=$RC"
  [ "$(starts)" = 1 ] || fail "$CASE: the roll started the VM again ($(starts) starts)"
  [ "$(calls "reset-failed microvm@research-agent.service")" = 0 ] || fail "$CASE: reset-failed by the roll"
  [ -s "$FS/run/notify/roll-research-agent" ] || fail "$CASE: no notification"
  marker && fail "$CASE: marker left"
  held 0 || held 1 && fail "$CASE: a slot is still held"
  echo "$CASE: exit 1 at once, the watchdog's to restart: ok"
fi

# ---- A runner staged while the roll gives up is still rolled ---------------
# A switch during the roll's ready wait stages a runner (the installer, which
# arms the retry timer). That timer fires scraperQuietSeconds on, into the
# roll still waiting: starting a running unit does nothing. The roll then
# gives up (unready past readyTimeoutSeconds, or a start failed for good);
# it must arm its retry itself, or nothing rolls the runner staged meanwhile.
for plan in mute fail; do
  CASE=giveup-relink-$plan
  if want "$CASE"; then
    ws "$CASE" research-agent
    [ -s "$W/install" ] || fail "$CASE: precondition: no installer (env install)"
    runner "$FS/store-a" "$NEW" bootable
    runner "$FS/store-c" "$C" bootable
    echo "$plan" > "$W/restart-plan"
    echo "bash '$W/install' research-agent '$FS/store-c' '$FS/toplevel-c' >> '$W/install.log' 2>&1" > "$W/on-restart"
    run_roll
    [ "$RC" = 1 ] || fail "$CASE: precondition: the roll did not give up (rc=$RC)"
    [ "$(link current)" = "$FS/store-a" ] && [ "$(link next)" = "$FS/store-c" ] \
      || fail "$CASE: precondition: current $(link current) next $(link next), want store-a and the staged store-c"
    [ "$(retry_arms)" -ge 1 ] \
      || fail "$CASE: gave up with store-c staged (next != current) and armed no retry: nothing rolls it"
    marker && fail "$CASE: marker left"
    held 0 || held 1 && fail "$CASE: a slot is still held"
    if [ "$plan" = fail ]; then
      # The retry, once the scraper runs store-c's code: the VM is still
      # failed, and the runner staged meanwhile becomes `current`. (It runs
      # scraperQuietSeconds after the give-up, long past the handoff.)
      scraper_at "$C/scraper"
      set_var "$W/roll" HANDOFF_S 0
      run_roll
      [ "$RC" = 0 ] || fail "$CASE: the retry: rc=$RC"
      [ "$(link current)" = "$FS/store-c" ] \
        || fail "$CASE: the retry left current at $(link current), not the staged store-c"
    fi
    echo "$CASE: gave up, retry armed for the runner staged meanwhile: ok"
  fi
done

# ---- A VM that runs no guest still takes a change ---------------------------
# The promoted runner (store-a) cannot start: microvm@ failed for good, or
# sits between two of Restart='s attempts (activating, auto-restart). A revert
# stages the previous runner (store-b) as `next`. Nothing to drain: the roll
# approves it (its checks passed, every slot held) and starts nothing; the
# next start, Restart='s or the watchdog's, boots it. Left as it was, every
# start boots store-a again.
for st in failed auto-restart; do
  CASE=down-revert-$st
  if want "$CASE"; then
    ws "$CASE" research-agent
    S=$FS/var/lib/microvms/research-agent
    ln -sfn "$FS/store-a" "$S/current"; ln -sfn "$FS/store-a" "$S/booted"
    ln -sfn "$FS/store-b" "$S/next"
    scraper_at "$OLD/scraper"           # the scraper's revert rolled first
    if [ "$st" = failed ]; then echo failed > "$W/vmstate"
    else echo activating > "$W/vmstate"; echo auto-restart > "$W/substate"; fi
    run_roll
    [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
    [ "$(link current)" = "$FS/store-b" ] \
      || fail "$CASE: current $(link current): a $st VM's every start boots the runner that cannot start, not the staged store-b"
    [ "$(starts)" = 0 ] || fail "$CASE: the roll started the VM ($(starts) starts); its next start is Restart='s or the watchdog's"
    [ "$(cat "$W/vmstate")" = "$([ "$st" = failed ] && echo failed || echo activating)" ] \
      || fail "$CASE: the roll changed the unit's state to $(cat "$W/vmstate")"
    marker && fail "$CASE: marker left"
    held 0 || held 1 && fail "$CASE: a slot is still held"
    echo "$CASE: current := the staged runner, nothing started: ok"
  fi
done

# The same order as any roll: a research VM that runs no guest is not
# approved onto code the scraper does not run yet; it defers, retry armed.
CASE=down-gated
if want "$CASE"; then
  ws "$CASE" research-agent
  echo failed > "$W/vmstate"
  scraper_at "$OLD/scraper"
  run_roll
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
  [ "$(link current)" = "$FS/store-b" ] || fail "$CASE: current moved to $(link current) ahead of the scraper"
  logs "the scraper still runs $OLD, not $NEW; the research VM rolls after it" \
    || fail "$CASE: no order check for a VM that runs no guest"
  [ "$(retry_arms)" = 1 ] || fail "$CASE: a pending change was dropped: no retry armed"
  logs "holding slot" && fail "$CASE: took a slot for a roll the scraper's code forbids"
  echo "$CASE: deferred on the scraper, current unchanged: ok"
fi

# The scraper the same, without its quiet wait: a scraper that runs no guest
# has no session to wait for (scraperQuietSeconds raised to tell).
CASE=down-revert-scraper
if want "$CASE"; then
  ws "$CASE" scraper
  set_var "$W/roll" QUIET 30
  S=$FS/var/lib/microvms/scraper
  ln -sfn "$FS/store-a" "$S/current"; ln -sfn "$FS/store-a" "$S/booted"
  ln -sfn "$FS/store-b" "$S/next"
  echo failed > "$W/vmstate"
  run_roll 60
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
  [ "$(link current)" = "$FS/store-b" ] || fail "$CASE: current $(link current), not the staged store-b"
  [ "$(starts)" = 0 ] || fail "$CASE: the roll started the scraper"
  [ "$ELAPSED" -lt 20 ] || fail "$CASE: ${ELAPSED}s: the roll waited for a scraper that runs no guest to go quiet"
  grep -qx "systemctl start --no-block research-vm-roll@research-agent.service" "$W/calls.log" \
    || fail "$CASE: the research roll was not started after the scraper's"
  echo "$CASE: current := the staged runner in ${ELAPSED}s: ok"
fi

# `next` moving on during every roll: after three rolls, defer (retry armed),
# never just stop.
CASE=relink-cap
if want "$CASE"; then
  ws "$CASE" scraper
  echo '{"status":"ok","open_sessions":0,"pending_artifacts":0}' > "$W/health-pre"
  set_var "$W/roll" HANDOFF_S 0
  cat > "$W/on-restart" <<STUB
n=\$(ls -d "$FS"/store-n* 2>/dev/null | wc -l)
d="$FS/store-n\$n"; mkdir -p "\$d/share/microvm/virtiofs/workspace"
echo "/nix/store/\$n\$n\$n-research-agent-src/scraper" > "\$d/share/microvm/virtiofs/workspace/source"
ln -sfn "\$d" "$FS/var/lib/microvms/scraper/next"
STUB
  run_roll
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
  [ "$(starts)" = 3 ] || fail "$CASE: expected three rolls, got $(starts)"
  [ "$(retry_arms)" = 1 ] || fail "$CASE: stopped after three rolls with a change pending and no retry armed"
  echo "$CASE: three rolls, then a deferral: ok"
fi

# ---- The installer: stages `next`; seeds `current` only when unbootable -----
CASE=install
if want "$CASE"; then
  ws "$CASE" research-agent
  [ -s "$W/install" ] || fail "$CASE: precondition: no installer (env install)"
  S=$FS/var/lib/microvms/research-agent
  runner "$FS/store-a" "$NEW" bootable
  runner "$FS/store-b" "$OLD" bootable
  # The scraper approved NEW (its `current`): the research VM may follow.
  runner "$FS/store-sa" "$NEW/scraper" bootable
  ln -sfn "$FS/store-sa" "$FS/var/lib/microvms/scraper/current"
  inst() { bash "$W/install" research-agent "$1" "$FS/toplevel" >> "$W/install.log" 2>&1 || fail "$CASE: installer rc=$?: $(cat "$W/install.log")"; }
  # Fresh: no runner link at all. current seeded from next.
  rm "$S/next" "$S/current" "$S/booted"
  inst "$FS/store-a"
  [ "$(link next)" = "$FS/store-a" ] && [ "$(link current)" = "$FS/store-a" ] \
    || fail "$CASE: fresh install: next $(link next) current $(link current), want store-a for both"
  [ "$(readlink "$S/toplevel")" = "$FS/toplevel" ] || fail "$CASE: no toplevel link"
  [ "$(stat -c %U "$S/next")" = "$OWNER" ] && [ "$(stat -c %U "$S/current")" = "$OWNER" ] \
    || fail "$CASE: the links are not owned as microvm.nix's"
  [ "$(timer_arms)" = 1 ] || fail "$CASE: fresh install armed no retry"
  # A switch: current bootable, left alone; next moves; retry armed.
  ln -sfn "$FS/store-b" "$S/current"
  inst "$FS/store-c-runner"
  [ "$(link next)" = "$FS/store-c-runner" ] || fail "$CASE: switch: next $(link next)"
  [ "$(link current)" = "$FS/store-b" ] || fail "$CASE: switch: the installer moved a bootable current to $(link current)"
  [ "$(timer_arms)" = 2 ] || fail "$CASE: switch: a new next armed no retry"
  # Same runner again (every switch re-runs it): nothing armed.
  inst "$FS/store-c-runner"
  [ "$(timer_arms)" = 2 ] || fail "$CASE: an unchanged next armed the retry"
  # current dangling (its runner gone), the scraper's approved runner on
  # store-a's code: seeded from next.
  ln -sfn "$FS/gone" "$S/current"
  inst "$FS/store-a"
  [ "$(link current)" = "$FS/store-a" ] || fail "$CASE: a dangling current was not seeded: $(link current)"
  grep -q "seeded" "$W/install.log" || fail "$CASE: the seed is not logged"
  echo "$CASE: next staged, current seeded only when unbootable, retry armed on change: ok"
fi

# The research VM's seed keeps the roll's order (#444 AF1Q1): `current`
# moves to the staged runner only when the scraper's approved runner (its
# `current`, what its every start boots) mounts the same code. Otherwise the
# installer leaves `current` and arms the retry: the roll approves it once
# the scraper runs that code. Fresh (no link at all) the same.
CASE=install-order
if want "$CASE"; then
  ws "$CASE" research-agent
  [ -s "$W/install" ] || fail "$CASE: precondition: no installer (env install)"
  S=$FS/var/lib/microvms/research-agent
  runner "$FS/store-sb" "$OLD/scraper" bootable
  ln -sfn "$FS/store-sb" "$FS/var/lib/microvms/scraper/current"   # the scraper approved OLD
  ln -sfn "$FS/gone" "$S/current"
  bash "$W/install" research-agent "$FS/store-a" "$FS/toplevel" > "$W/install.log" 2>&1 || fail "$CASE: installer rc=$?: $(cat "$W/install.log")"
  [ "$(link current)" = "$FS/gone" ] \
    || fail "$CASE: the installer seeded current ($(link current), NEW) while the scraper's approved runner is OLD: the research VM's next start boots code ahead of the scraper"
  grep -q "the scraper's approved runner" "$W/install.log" || fail "$CASE: the left seed is not logged: $(cat "$W/install.log")"
  [ "$(timer_arms)" = 1 ] || fail "$CASE: no retry armed for the seed left to the roll"
  rm "$S/next" "$S/current" "$S/booted"
  : > "$W/calls.log"
  bash "$W/install" research-agent "$FS/store-a" "$FS/toplevel" >> "$W/install.log" 2>&1 || fail "$CASE: installer rc=$?"
  [ "$(link current)" = none ] || fail "$CASE: fresh: seeded current ($(link current)) ahead of the scraper"
  [ "$(timer_arms)" = 1 ] || fail "$CASE: fresh: no retry armed"
  # The scraper's own seed has no order to keep: always from next.
  ws "$CASE-scraper" scraper
  rm "$FS/var/lib/microvms/scraper/current"
  bash "$W/install" scraper "$FS/store-a" "$FS/toplevel" > "$W/install.log" 2>&1 || fail "$CASE: scraper installer rc=$?"
  [ "$(link current)" = "$FS/store-a" ] || fail "$CASE: the scraper's first install did not seed current: $(link current)"
  echo "$CASE: the research VM's seed waits for the scraper's approved code, the scraper's does not: ok"
fi

# A research VM whose `current` names no bootable runner never started
# (microvm@'s condition refused the switch's start), so the roll is the
# one to approve the staged runner, after its order check, and to start the
# VM the switch meant to start. An operator's stop (condition passed) it
# leaves stopped. Behind the scraper, it defers and current stays.
for variant in refused stopped gated; do
  CASE=unbootable-current-$variant
  if want "$CASE"; then
    ws "$CASE" research-agent
    S=$FS/var/lib/microvms/research-agent
    ln -sfn "$FS/gone" "$S/current"; rm "$S/booted"
    echo inactive > "$W/vmstate"
    if [ "$variant" = stopped ]; then echo yes; else echo no; fi > "$W/condition"
    [ "$variant" = gated ] && scraper_at "$OLD/scraper"
    mv "$W/stubs/systemctl" "$W/stubs/systemctl.real"
    printf '#!%s\n[ "$*" = "show -P ConditionResult microvm@research-agent.service" ] && exec cat "%s/condition"\nexec "%s/stubs/systemctl.real" "$@"\n' \
      "$BASH_BIN" "$W" "$W" > "$W/stubs/systemctl"
    chmod +x "$W/stubs/systemctl"
    run_roll
    [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
    started=$(calls "start --no-block microvm@research-agent.service")
    if [ "$variant" = gated ]; then
      [ "$(link current)" = "$FS/gone" ] || fail "$CASE: current moved to $(link current) ahead of the scraper"
      logs "the scraper still runs $OLD, not $NEW" || fail "$CASE: no order check"
      [ "$(retry_arms)" = 1 ] || fail "$CASE: no retry armed"
      [ "$started" = 0 ] || fail "$CASE: started the VM"
    else
      [ "$(link current)" = "$FS/store-a" ] \
        || fail "$CASE: current $(link current): a VM with no bootable current must take the staged runner once the scraper runs its code"
      [ "$(starts)" = 0 ] || fail "$CASE: restarted a VM that runs no guest"
      if [ "$variant" = refused ]; then
        [ "$started" = 1 ] || fail "$CASE: the start the switch meant (refused for want of a runner) was not made: $started starts"
      else
        [ "$started" = 0 ] || fail "$CASE: started a VM an operator stopped"
      fi
    fi
    marker && fail "$CASE: marker left"
    held 0 || held 1 && fail "$CASE: a slot is still held"
    echo "$CASE: ok"
  fi
done

# ---- What a preserved `current` mounts is pinned (#444 AF1Q3) --------------
# The VM stopped (no `booted`: microvm-set-booted@'s stop removed it), its
# bootable `current` kept by the installer: the next start boots it, so its
# share source (named with the store context dropped) needs a GC root even
# when no roll restarts anything.
CASE=gcroot-current
if want "$CASE"; then
  ws "$CASE" research-agent
  rm "$FS/var/lib/microvms/research-agent/booted"
  echo inactive > "$W/vmstate"
  run_roll
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
  logs "not needed: microvm@research-agent is inactive" || fail "$CASE: precondition: the roll had something to do"
  [ "$(readlink "$FS/gcroots/research-vm-research-agent-current-src" 2>/dev/null)" = "$OLD" ] \
    || fail "$CASE: no GC root for the source current mounts ($OLD): [$(ls "$FS/gcroots" | tr '\n' ' ')]"
  echo "$CASE: current's source pinned with the VM stopped: ok"
fi
