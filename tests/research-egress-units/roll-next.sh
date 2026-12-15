# The roll's three runner links (research-vm-roll.nix, header): every switch
# stages `next` (install-microvm-<vm>, the installer); only the roll moves
# `current` to it, once, holding every slot, after its checks; `booted` is
# what the VM runs, and every start boots `current`.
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
# restart did not complete): pending in the roll of every version. The stop
# cases start here; their runner links are not what they test.
promoted() { ln -sfn "$FS/store-a" "$FS/var/lib/microvms/$INST/current"; }
timer_arms() { calls "restart --no-block research-vm-roll-retry-$INST.timer"; }
retry_arms() { calls "restart research-vm-roll-retry-$INST.timer"; }

# ---- Only the roll moves `current`, and boots what it read -----------------
# A switch re-links `next` while the roll waits for its guest (#444 tVbH). The
# restart boots the runner the roll read with every slot held, T (store-a),
# never the one staged meanwhile; the next pass rolls that one.
CASE=next-relink-ready
if want "$CASE"; then
  ws "$CASE" research-agent
  runner "$FS/store-c" "$C"
  set_var "$W/roll" HANDOFF_S 0
  # What each restart boots: `current` as the restart stub reads it.
  echo "readlink '$FS/var/lib/microvms/research-agent/current' >> '$W/booted-at'; [ -e '$W/relinked' ] || { ln -sfn '$FS/store-c' '$FS/var/lib/microvms/research-agent/next'; : > '$W/relinked'; }" > "$W/on-restart"
  run_roll
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
  [ "$(starts)" = 2 ] || fail "$CASE: expected two restarts, got $(starts)"
  [ "$(sed -n 1p "$W/booted-at")" = "$FS/store-a" ] \
    || fail "$CASE: the first restart booted $(sed -n 1p "$W/booted-at"): the roll must boot the runner it read (store-a), not one staged during its restart"
  [ "$(link booted)" = "$FS/store-c" ] && [ "$(link current)" = "$FS/store-c" ] \
    || fail "$CASE: booted $(link booted) current $(link current), want store-c for both after the second pass"
  vm_locked && fail "$CASE: VM lock still held"
  held 0 || held 1 && fail "$CASE: a slot is still held"
  echo "$CASE: booted the runner it read, then rolled the one staged meanwhile: ok"
fi

# The same for the scraper (through its quiet wait): the second pass rolls again,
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

# ---- An operator's stop is honoured after the restart too ------------------
# Stopped while the roll waits for the guest (#444 review body): no further
# start, every slot and the VM lock back, exit 0.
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
  vm_locked && fail "$CASE: VM lock still held"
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
  vm_locked && fail "$CASE: VM lock still held"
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
# every slot and the VM lock back, notify, exit 1.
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
  vm_locked && fail "$CASE: VM lock still held"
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
    vm_locked && fail "$CASE: VM lock still held"
    held 0 || held 1 && fail "$CASE: a slot is still held"
    if [ "$plan" = fail ]; then
      # The retry: the VM is still failed, and the runner staged meanwhile
      # becomes `current`. (It runs scraperQuietSeconds after the give-up,
      # long past the handoff.)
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
    if [ "$st" = failed ]; then echo failed > "$W/vmstate"
    else echo activating > "$W/vmstate"; echo auto-restart > "$W/substate"; fi
    run_roll
    [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
    [ "$(link current)" = "$FS/store-b" ] \
      || fail "$CASE: current $(link current): a $st VM's every start boots the runner that cannot start, not the staged store-b"
    [ "$(starts)" = 0 ] || fail "$CASE: the roll started the VM ($(starts) starts); its next start is Restart='s or the watchdog's"
    [ "$(cat "$W/vmstate")" = "$([ "$st" = failed ] && echo failed || echo activating)" ] \
      || fail "$CASE: the roll changed the unit's state to $(cat "$W/vmstate")"
    vm_locked && fail "$CASE: VM lock still held"
    held 0 || held 1 && fail "$CASE: a slot is still held"
    echo "$CASE: current := the staged runner, nothing started: ok"
  fi
done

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
  # No scraper state at all: the research VM's seed depends on nothing else.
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
  # current dangling (its runner gone): seeded from next.
  ln -sfn "$FS/gone" "$S/current"
  inst "$FS/store-a"
  [ "$(link current)" = "$FS/store-a" ] || fail "$CASE: a dangling current was not seeded: $(link current)"
  grep -q "seeded" "$W/install.log" || fail "$CASE: the seed is not logged"
  echo "$CASE: next staged, current seeded only when unbootable, retry armed on change: ok"
fi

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

# ---- Ready is the approved runner's guest answering (#444 EGUR0) -----------
# `booted` is what the running guest booted: microvm-set-booted@ points it at
# `current` at every start, once the stop before it has finished. So a guest
# answering while `booted` still names another runner is the OLD guest, and
# the slots stay held until booted flips to T and T's guest answers.
#
# detached_restart <state>: the roll's restart call returns at once (exit 1,
# "did not finish cleanly") and the job runs on without it: the unit is
# <state>, the old guest answers and `booted` names the old runner, until
# flip_booted.
detached_restart() {
  echo detached > "$W/restart-plan"
  : > "$W/up"
  printf 'echo %s > %q\n' "$1" "$W/vmstate" > "$W/on-restart"
}
# flip_booted: 2 s after the roll's restart call, the job's start:
# booted -> current (T), the unit active, T's guest up. Who holds each slot
# just before is recorded in $W/at-flip (the roll is the only holder here;
# probed from the harness, which holds none of the roll's descriptors).
flip_booted() {
  for _ in $(seq 200); do [ "$(starts)" -ge 1 ] && break; "$REALSLEEP" 0.05; done
  [ "$(starts)" -ge 1 ] || fail "$CASE: precondition: the roll never restarted the VM"
  "$REALSLEEP" 2
  for l in 0 1; do if held "$l"; then echo "$l held"; else echo "$l free"; fi; done > "$W/at-flip"
  ln -sfn "$(link current)" "$FS/var/lib/microvms/$INST/booted"
  echo active > "$W/vmstate"
}
# held_until_flip: the roll ended ready on T with every slot held up to the
# flip, and nothing notified.
held_until_flip() {
  wait "$ROLL"; RC=$?
  grep -qx "0 held" "$W/at-flip" && grep -qx "1 held" "$W/at-flip" \
    || fail "$CASE: a slot was free before booted named the approved runner (at the flip: $(tr '\n' ' ' < "$W/at-flip")); rc=$RC"
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC: the roll gave up instead of waiting for the runner it approved"
  [ "$(link booted)" = "$FS/store-a" ] || fail "$CASE: booted $(link booted), want store-a"
  [ ! -e "$FS/run/notify/roll-research-agent" ] || fail "$CASE: the roll notified a give-up"
  [ "$(starts)" = 1 ] || fail "$CASE: the roll restarted the VM $(starts) times"
  vm_locked && fail "$CASE: VM lock still held"
  held 0 || held 1 && fail "$CASE: a slot is still held"
}

# The restart job replaced by another restart: the unit stays active and the
# old guest answers until the replacing job runs it.
CASE=restart-replaced
if want "$CASE"; then
  ws "$CASE" research-agent
  set_var "$W/roll" READY_TIMEOUT 8
  detached_restart active
  bg_roll
  flip_booted
  held_until_flip
  echo "$CASE: every slot held until booted named the approved runner, then ready: ok"
fi

# A stop that outlives the restart call: the unit deactivating, the old guest
# still answering.
CASE=ready-old-guest
if want "$CASE"; then
  ws "$CASE" research-agent
  set_var "$W/roll" READY_TIMEOUT 8
  detached_restart deactivating
  bg_roll
  flip_booted
  held_until_flip
  echo "$CASE: not ready on the old guest; every slot held until booted flipped: ok"
fi

# ---- Every slot file is drained, not only 0..SLOTS-1 (#444 EGURH) -----------
# A switch lowered researchAgent.slots (2 -> 1). The roll it brings has
# SLOTS=1; an MCP started before it still runs with RESEARCH_SLOTS=2, and its
# call holds slot 1 (systemd-tmpfiles leaves agent.lock.1 until reboot). The
# roll must wait for that call and restart holding slot 1 too.
CASE=slot-shrink
if want "$CASE"; then
  ws "$CASE" research-agent
  set_var "$W/roll" SLOTS 1
  set_var "$W/roll" SLOT_WAIT 20
  hold_until "$FS/lock/agent.lock.1" "$W/release-1"
  bg_roll
  "$REALSLEEP" 1
  touch "$W/release-1"; wait "$HOLDER"
  wait "$ROLL"; RC=$?
  [ "$RC" = 0 ] || fail "$CASE: rc=$RC"
  [ "$(starts)" = 1 ] || fail "$CASE: expected one restart, got $(starts)"
  at_restart "0 held" && at_restart "1 held" \
    || fail "$CASE: restarted with slot 1 not the roll's (a live MCP's call could run on it): $(tr '\n' ' ' < "$W/at-restart" 2>/dev/null)"
  held 0 || held 1 && fail "$CASE: a slot is still held"
  echo "$CASE: drained agent.lock.1 with SLOTS=1: ok"
fi

# ---- One scraper readiness probe: the roll's and its watchdog's (#444 CnFgg) -
# /health sends a whole status-ok body and then its transfer fails (curl exit
# 28: the timeout). Not healthy for the roll's ready(), and not for the
# watchdog either, whose strike the roll's give-up hands the VM to.
CASE=health-timeout
if want "$CASE"; then
  ws "$CASE" scraper
  cat > "$W/stubs/curl" <<STUB
#!$BASH_BIN
echo "curl \$*" >> "$W/calls.log"
echo '{"status":"ok","open_sessions":0,"pending_artifacts":0}'
exit 28
STUB
  : > "$W/up"
  echo inactive > "$W/rollstate"
  echo 0 > "$FS/run/hc/fail-count"; echo 0 > "$FS/run/hc/last-restart-epoch"
  hc
  grep -q '^ssh-keyscan' "$W/calls.log" && grep -q '^curl' "$W/calls.log" \
    || fail "$CASE: precondition: the watchdog did not probe sshd and /health"
  [ "$(cat "$FS/run/hc/fail-count")" = 1 ] \
    || fail "$CASE: a /health that timed out (curl rc 28) after an ok body cleared the watchdog's strikes: fail-count $(cat "$FS/run/hc/fail-count")"
  run_roll
  [ "$RC" = 1 ] || fail "$CASE: the roll took a /health that timed out as ready (rc=$RC)"
  echo "$CASE: curl rc 28 is unhealthy to the watchdog and unready to the roll: ok"
fi
