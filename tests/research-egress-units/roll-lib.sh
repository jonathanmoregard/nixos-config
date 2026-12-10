# Shared by roll-harness.sh and roll-next.sh: the GENERATED research-vm-roll
# script (the unit's own ExecStart), run against a private file tree with
# systemctl, curl, ssh-keyscan, ssh and sleep stubbed; the research-agent
# watchdog script beside it; the generated installer (install-microvm-<vm>'s
# script) and the roll unit's ExecStopPost backstop. Time is real; the
# timings are shrunk by rewriting their assignments in a copy.
#
# Inputs (env): roll (the generated script), healthcheck and
# scraperHealthcheck (the two watchdogs' filled script texts), install (the
# installer) and backstop (the roll unit's ExecStopPost).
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
# open: release every holder and server by its flag, kill every job with
# all its descendants, and reap them.
stop_jobs() {
  local f p
  for f in "$PWD"/ws/*/*.held; do [ -e "$f" ] && : > "${f%.held}"; done
  for f in "$PWD"/ws/*; do [ -d "$f" ] && : > "$f/stop"; done
  for p in $(jobs -p); do kill_tree "$p"; done
  wait 2>/dev/null
}
# kill_tree <pid>: the process and every descendant. A job's process group
# is not enough: a non-interactive shell runs its jobs in ITS group, so
# `kill -- -<job>` finds none, and a holder `flock F sleep 30 &` is flock(1)
# with sleep its child, which keeps the inherited lock when only flock dies.
# Stopped first, so it forks nothing meanwhile.
kill_tree() {
  local c
  kill -STOP "$1" 2>/dev/null
  for c in $(pgrep -P "$1"); do kill_tree "$c"; done
  kill -KILL "$1" 2>/dev/null
}

REALSLEEP=$(command -v sleep)
BASH_BIN=$(command -v bash)
OWNER=$(id -un)
GROUP=$(id -gn)

# rewrite <src> <dst> <fs>: the production paths moved under <fs>, and the
# runner links' owner (microvm:kvm, which only root may chown to) is the
# build user. Refuses to run a copy that still names a production path (a
# pattern that stopped matching would otherwise aim the harness at the
# host's real files).
rewrite() {
  local src=$1 dst=$2 fs=$3
  sed -e "s|/var/lib/microvms|$fs/var/lib/microvms|g" \
      -e "s|microvm:kvm|$OWNER:$GROUP|g" \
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
# set_var_if: the same, for a knob only some versions of the script have.
set_var_if() {
  if grep -q "^ *$2=" "$1"; then set_var "$@"; fi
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

# staged <script> <W> <name>: <script> (a writeShellApplication: the roll or
# the installer) at <W>/<name>, paths moved under FS, stubs first on PATH.
staged() {
  local orig_path
  orig_path=$(sed -n 's/^export PATH="\(.*\):\$PATH"$/\1/p' "$1")
  [ -n "$orig_path" ] || fail "$1 has no 'export PATH=\"...:\$PATH\"' line"
  rewrite "$1" "$2/$3" "$FS"
  sed -i "s|^export PATH=.*|export PATH=\"$2/stubs:$orig_path:\$PATH\"|" "$2/$3"
}

# ws <name> <inst>: a fresh workspace W with fs FS, the rewritten roll at
# $W/roll, the installer at $W/install, the ExecStopPost backstop at
# $W/backstop and stubs in $W/stubs. The runner links are what a switch
# leaves: `next` (store-a, the switch's runner, mounting NEW) staged, and
# `current` = `booted` (store-b, mounting OLD), the runner the last roll
# approved and the VM runs. Behaviour files:
#   vmstate         microvm@<inst> ActiveState
#   substate        its SubState, when a case sets one (`auto-restart`: between
#                   two of Restart='s attempts, ActiveState activating)
#   restart-plan    one word per restart of microvm@ (`systemctl restart` or
#                   `try-restart` of a running unit): ok | fail | slow
#                   (activating, no guest yet: the case finishes the start)
#                   | mute (active, the guest never answers); the last word
#                   repeats. Every start first points
#                   `booted` at `current`, as microvm-set-booted@ does.
#   up              exists once a restart succeeded: the guest answers
#   health-pre      /health before `up` (while active): `unreachable` or JSON;
#                   for the research VM, the scraper's /health (ok unless set)
#   health-post     /health after `up` (default: ok and idle)
ws() {
  W=$PWD/ws/$1
  INST=$2
  FS=$W/fs
  mkdir -p "$W/stubs" "$FS"/{var/lib/microvms/$INST,lock,run/research-agent,run/research-vm-roll/$INST,run/notify,run/hc,var/lib/research-vm-roll,var/lib/research-agent,gcroots,store-a,store-b}
  staged "$roll" "$W" roll
  [ "$(grep -c '"$owner" != jonathan' "$W/roll")" = 1 ] || fail "roll script's slot-owner check changed shape"
  sed -i "s|\"\$owner\" != jonathan|\"\$owner\" != $OWNER|" "$W/roll"
  set_var "$W/roll" QUIET 2
  set_var "$W/roll" READY_TIMEOUT 4
  set_var_if "$W/roll" RESTART_BACKOFF 1
  set_var_if "$W/roll" RESTART_BACKOFF_MAX 2
  set_var "$W/roll" SLOT_WAIT 2
  [ -z "${install:-}" ] || staged "$install" "$W" install
  [ -z "${backstop:-}" ] || rewrite "$backstop" "$W/backstop" "$FS"
  ln -s "$FS/store-a" "$FS/var/lib/microvms/$INST/next"
  ln -s "$FS/store-b" "$FS/var/lib/microvms/$INST/current"
  ln -s "$FS/store-b" "$FS/var/lib/microvms/$INST/booted"
  # Runners name their /workspace share source (the scraper's is
  # <src>/scraper): next mounts NEW, current and booted OLD. For the
  # research VM the scraper has already rolled to NEW, so the ordering gate
  # passes unless a case says otherwise (scraper_at).
  local sub=""
  [ "$INST" = scraper ] && sub=/scraper
  source_file "$FS/store-a" "$NEW$sub"
  source_file "$FS/store-b" "$OLD$sub"
  # Both bootable (bin/microvm-run, what microvm@'s ConditionPathExists and
  # the installer's seed check look for), as a switch's runners are.
  mkdir -p "$FS/store-a/bin" "$FS/store-b/bin"
  : > "$FS/store-a/bin/microvm-run"
  : > "$FS/store-b/bin/microvm-run"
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
  "show -P SubState microvm@$INST.service") cat "$W/substate" 2>/dev/null || true ;;
  "show -P ActiveState research-vm-roll@$INST.service") cat "$W/rollstate" ;;
  "is-active microvm@$INST.service") cat "$W/vmstate" ;;
  "reset-failed microvm@$INST.service")
    if [ "\$(cat "$W/vmstate")" = failed ]; then echo inactive > "$W/vmstate"; fi ;;
  "restart microvm@$INST.service"|"try-restart microvm@$INST.service")
    # try-restart of a unit that is not running does nothing (an operator's
    # stop stays a stop).
    if [ "\$1" = try-restart ]; then
      case "\$(cat "$W/vmstate")" in inactive|failed) exit 0 ;; esac
    fi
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
    # microvm-set-booted@, at every start: booted -> what current names.
    ln -sfn "\$(readlink "$FS/var/lib/microvms/$INST/current")" "$FS/var/lib/microvms/$INST/booted"
    n=\$(grep -cE "^systemctl (try-)?restart microvm@" "$W/calls.log")
    w=\$(sed -n "\${n}p" "$W/restart-plan"); [ -n "\$w" ] || w=\$(tail -n 1 "$W/restart-plan")
    if [ "\$w" = ok ]; then echo active > "$W/vmstate"; : > "$W/up"; exit 0; fi
    if [ "\$w" = slow ]; then echo activating > "$W/vmstate"; exit 0; fi
    if [ "\$w" = mute ]; then echo active > "$W/vmstate"; exit 0; fi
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
# starts: restarts of this workspace's VM, either verb.
starts() { grep -cxE "systemctl (try-)?restart microvm@$INST\.service" "$W/calls.log" || true; }
held() { ! flock -n "$FS/lock/agent.lock.$1" true; }
marker() { [ -e "$FS/run/research-agent/rolling" ]; }
logs() { grep -qF "$1" "$W/out.log"; }
# link <next|current|booted>: where that runner link of this VM points.
link() { readlink "$FS/var/lib/microvms/$INST/$1" 2>/dev/null || echo none; }
# wait_marker: up to 10 s for the roll to set the marker (it logs "holding
# slot" before it marks, so that line is no proof the marker is there yet).
wait_marker() {
  local _
  for _ in $(seq 200); do marker && return 0; "$REALSLEEP" 0.05; done
  fail "${CASE:-?}: the roll never set the marker"
}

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

# two_ws <name>: workspace A (scraper, rolls: idle) in W/FS, and B
# (research-agent) in WB, pointed at A's slots and A's roll lock, as both
# instances share /home/jonathan/.cache/research-agent and
# /var/lib/research-vm-roll in production.
two_ws() {
  ws "$1-b" research-agent; WB=$W; FSB=$FS; local fsb=$FS
  ws "$1-a" scraper; WA=$W; FSA=$FS
  echo '{"status":"ok","open_sessions":0,"pending_artifacts":0}' > "$WA/health-pre"
  set_var "$WB/roll" LOCK_DIR "$FSA/lock"
  set_var "$WB/roll" ROLL_LOCK "$FSA/var/lib/research-vm-roll/roll.lock"
  # B's stub records the slots it holds at its restart: the shared ones.
  sed -i "s|$fsb/lock/|$FSA/lock/|g" "$WB/stubs/systemctl"
  # B's backstop: the shared roll lock and marker.
  [ ! -e "$WB/backstop" ] || sed -i "s|$fsb/|$FSA/|g" "$WB/backstop"
}
# as_a / as_b: point the helpers (W, INST) at one roll.
as_a() { W=$WA; INST=scraper; }
as_b() { W=$WB; INST=research-agent; }
