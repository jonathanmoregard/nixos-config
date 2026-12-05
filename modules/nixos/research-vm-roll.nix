{ config, lib, pkgs, ... }:
# Zero-downtime machinery for the research-agent egress-broker switchover
# (research-agent docs/egress-broker.md §12): the drained VM roll, the
# research-slot files it locks, the deploy-era marker the MCP server
# reads, and the G3 gate script.
#
# Why a roll at all: microvm.nix restarts a declarative VM whenever its
# guest toplevel changes (restartIfChanged, default true), i.e. in the
# middle of whatever research call is running. Both VMs set
# restartIfChanged = false, and which runner a VM boots is decided by three
# links in /var/lib/microvms/<vm> (the A/B shape of /run/current-system and
# /run/booted-system):
#
#   next     what the last switch staged. install-microvm-<vm> (its script
#            replaced here, `installScript`) re-links it on every switch, and
#            points `current` at it only when `current` names no bootable
#            runner (a first install, a runner gone). A changed `next` arms
#            research-vm-roll-retry-<vm>.timer.
#   current  the last runner a roll approved. Only the roll moves it, once
#            per roll, holding every slot, after its checks. Every start of
#            microvm@<vm> boots it (microvm.nix's ExecStart), whoever starts
#            it: the roll, Restart=always, the watchdog after failed probes,
#            an operator, a host boot.
#   booted   what the running VM booted (microvm-set-booted@, at its start).
#
# `current` can lag the system profile, so it and `booted` are GC roots
# (tmpfiles, indirect: /nix/var/nix/gcroots/microvm/<vm>-{current,booted});
# their runners name their share source with the store context dropped, so
# research-vm-<vm>-{current,booted}-src pin that too.
#
# The roll, research-vm-roll@<vm>:
#   1. need:    `next` != `current`, or the VM active and `booted` !=
#               `current`. A VM starting or stopping outside the roll
#               defers (below); a stopped one is left alone: its next start
#               boots `current`, and the path unit runs the roll after it.
#               One that runs no guest (failed, or between two of Restart='s
#               attempts) has nothing to drain and no start of the roll's
#               to wait for: the roll approves `next` all the same (order,
#               drain, mark, promote, below) and starts nothing; its next
#               start (Restart=, its watchdog, an operator) boots it. Else a
#               revert of a runner that cannot start never lands: every
#               start boots that runner again;
#      order:   research VM only: the scraper must already RUN the code the
#               roll would boot (its booted runner's workspace source is the
#               store path `next` mounts) and answer /health ok, checked
#               before the drain and again, against the runner the roll
#               then promotes, with every slot held. Otherwise the roll
#               defers (below), holding nothing; every scraper roll run that
#               ends starts this one again, and a deferred one is retried
#               every scraperQuietSeconds and notified past 24 h pending.
#               No start boots a runner the roll did not approve, so the
#               research VM never runs code ahead of the scraper. When the
#               scraper rolls, the research VM's `current` is one generation
#               behind until its own roll, kicked by the scraper's, ends
#               (G3 refuses in that window);
#   2. drain:   flock the roll lock (one roll at a time); within 5 s of
#               the last roll's release, let the calls queued behind it
#               take their slots first; then every
#               research slot, probe first: all free, hold
#               them; one busy, wait for it holding none (the others keep
#               serving), then keep it and take the rest in order
#               (research() callers poll their slot for up to 1800 s, so held
#               slots delay calls, never fail them), for at most
#               slotWaitSeconds in all; the scraper additionally waits
#               for its /health to report 0 open sessions and 0 un-pulled
#               artifacts, for at most scraperQuietSeconds, and restarts
#               anyway when no probe in that window said busy (its
#               idleness unobservable: no counters, /health unreachable or
#               malformed). Past either cap it releases every slot, exits 0
#               and arms research-vm-roll-retry-<vm>.timer (calls must never
#               wait past their 1800 s slot budget; the three caps together
#               stay under it, asserted below);
#   3. mark:    as soon as every slot is held (before the scraper's quiet
#               wait and the order re-check): /run/research-agent/rolling,
#               which extends queued research() calls' slot wait, and this
#               VM's own /run/research-vm-roll/<vm>/marked, which its
#               watchdog skips its probe for while this unit is running.
#               The marker exists only while a live roll holds the roll
#               lock: the roll holding it removes it (release, deferral,
#               its exit trap); the next roll removes a stale one as it
#               takes the lock; ExecStopPost removes it only while the lock
#               is free (a busy lock is a live roll, and the marker its);
#   4. promote: still behind after the waits? Read `next` once (T); the
#               order re-check runs against T; pin T's share source;
#               `current` := T, atomically;
#   5. restart: one `systemctl try-restart microvm@<vm>` (its own graceful
#               ExecStop). try-restart leaves a stopped unit stopped, so an
#               operator's stop at any point is final;
#   6. ready:   the unit active again (the restart job done) and `booted`
#               == T, then research VM: sshd answers for `agent`; scraper:
#               /health ok. Stopped meanwhile: release, exit 0. Failed (a
#               start that failed for good): release, notify, exit 1: the
#               watchdog owns recovery (Restart=always retries a start
#               before that). Every give-up arms
#               research-vm-roll-retry-<vm>.timer: a switch during the roll
#               staged a runner it never looked at, and the installer's
#               retry of it fired into this run, a no-op while it ran;
#   7. release: marker, slots, then the roll lock; then need() again with
#               a fresh `next` (a switch during the roll): at most 3 rolls a
#               run, then defer.
# A guest that does not come back keeps the marker and the slots (queued
# calls wait instead of dialling a dead VM) for at most readyTimeoutSeconds
# from the restart. Past that the roll releases both, notifies, arms its
# retry and exits 1: the VM's watchdog, which skips its probe only while a
# roll runs, then restarts it under its own cooldown and give-up rules.
let
  cfg = config.researchAgent;
  lockDir = "/home/jonathan/.cache/research-agent";
  vms = [ "research-agent" "scraper" ];

  rollScript = pkgs.writeShellApplication {
    name = "research-vm-roll";
    runtimeInputs = with pkgs; [
      coreutils findutils util-linux systemd curl jq openssh
    ];
    text = ''
      inst=''${1:?instance}
      case "$inst" in
        research-agent|scraper) ;;
        *) echo "research-vm-roll: unknown instance $inst" >&2; exit 2 ;;
      esac

      STATE=/var/lib/microvms/$inst
      LOCK_DIR=${lockDir}
      SLOTS=${toString cfg.slots}
      MARKER=/run/research-agent/rolling
      OWN=/run/research-vm-roll/$inst/marked
      GCROOT=/nix/var/nix/gcroots/research-vm-$inst-booted-src
      CUR_GCROOT=/nix/var/nix/gcroots/research-vm-$inst-current-src
      NOTIFY=/run/microvm-healthcheck-notify/roll-$inst
      QUIET=${toString cfg.roll.scraperQuietSeconds}
      READY_TIMEOUT=${toString cfg.roll.readyTimeoutSeconds}
      SLOT_WAIT=${toString cfg.roll.slotWaitSeconds}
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
      RESEARCH_VM_KEY=${config.age.secrets.research-agent-host-key.path}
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
          rm -f "''${tmp:-}"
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
        if [ "''${#FDS[@]}" -gt 0 ]; then
          for fd in "''${FDS[@]}"; do exec {fd}<&-; done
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
            log "slot $i still held by a run after ''${SLOT_WAIT}s"
            return 1
          fi
          flock -x -w "$(( left < 60 ? left : 60 ))" "''${FDS[$i]}" && return 0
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
        DRAIN_WHY="a run held a slot for ''${SLOT_WAIT}s"
        exec {ROLL_FD}>>"$ROLL_LOCK" || config_error "cannot open the roll lock $ROLL_LOCK"
        if ! flock -n -x "$ROLL_FD"; then
          log "waiting for the roll lock (another roll holds it; no slot taken)"
          while :; do
            left=$(( DEADLINE - $(date +%s) ))
            if [ "$left" -le 0 ]; then
              log "the roll lock still held by another roll after ''${SLOT_WAIT}s"
              DRAIN_WHY="another roll held the roll lock for ''${SLOT_WAIT}s"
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
        released=''${released:-0}
        if [ $(( $(date +%s) - released )) -lt "$HANDOFF_S" ]; then
          log "the last roll released the slots under ''${HANDOFF_S}s ago; queued calls take them first"
          while [ "$(date +%s)" -lt $(( released + HANDOFF_S )) ]; do
            if [ "$(date +%s)" -ge "$DEADLINE" ]; then DRAIN_WHY="the roll lock and the handoff took ''${SLOT_WAIT}s"; return 1; fi; sleep 1
          done
        fi
        for ((i = 0; i < SLOTS; i++)); do
          open_slot "$LOCK_DIR/agent.lock.$i"
          FDS+=("$SLOT_FD")
        done
        for ((i = 0; i < SLOTS; i++)); do
          if ! flock -n -x "''${FDS[$i]}"; then busy=$i; break; fi
        done
        if [ -n "$busy" ]; then
          for ((i = 0; i < busy; i++)); do flock -u "''${FDS[$i]}"; done
          log "waiting for slot $busy (a run holds it; holding no slot meanwhile, the others keep serving)"
          wait_slot "$busy" || return 1
          log "holding slot $busy"
          for ((i = 0; i < SLOTS; i++)); do
            [ "$i" -eq "$busy" ] && continue
            if ! flock -n -x "''${FDS[$i]}"; then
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
        nxt=''${1:-$(link next)}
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
              log "scraper not idle after ''${QUIET}s ($busy); releasing every slot and deferring the roll"
              return 1
            fi
            if [ "$verdict" = legacy ]; then
              log "legacy scraper (no idle counters): every slot held for ''${QUIET}s, treating as idle"
            else
              log "scraper idleness unobservable for ''${QUIET}s (/health unreachable or malformed), never busy, every slot held: rolling anyway"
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
            give_up "microvm@$inst not ready ''${READY_TIMEOUT}s after a drained restart; released every slot and the marker, its watchdog takes over"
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
        log "deferred; every slot released; retrying in ''${QUIET}s ($1)"
        exit 0
      }

      pin_booted_src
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
          scraper_idle || defer "the scraper reported work for ''${QUIET}s"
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
          defer "the scraper reported work for ''${QUIET}s"
        fi
        if [ "$inst" = research-agent ] && ! scraper_reached "$T"; then defer "$GATE"; fi
        if [ "$DOWN" = 1 ]; then
          promote "$T"
          unmark
          release_all
          log "microvm@$inst runs no guest; $T approved without a start: its next start (Restart=, its watchdog, an operator) boots it"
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
    '';
  };

  # install-microvm-<vm>'s script (microvm.nix's re-links `current`, which
  # would boot the switch's runner at the VM's next start, whoever starts
  # it): stage the runner as `next`; `current` only when it names no
  # bootable runner (first install, or its runner gone). A changed `next`
  # arms the roll's retry timer: a roll running now (whose unit a start does
  # not re-run) may already have made its last check.
  installScript = pkgs.writeShellApplication {
    name = "research-vm-install";
    runtimeInputs = with pkgs; [ coreutils systemd ];
    text = ''
      vm=''${1:?vm}
      runner=''${2:?runner}
      toplevel=''${3:?toplevel}
      STATE=/var/lib/microvms/$vm
      # relink <name> <target>: atomically, owned as microvm.nix's links.
      relink() {
        ln -sfnT "$2" "$STATE/.$1.tmp"
        chown -h microvm:kvm "$STATE/.$1.tmp"
        mv -fT "$STATE/.$1.tmp" "$STATE/$1"
      }
      was=$(readlink "$STATE/next" 2>/dev/null || true)
      relink next "$runner"
      # microvm.nix's own: the toplevel in the unit keeps it changing with
      # the guest.
      ln -sfnT "$toplevel" "$STATE/toplevel"
      if [ ! -e "$STATE/current/bin/microvm-run" ]; then
        relink current "$runner"
        echo "install-microvm-$vm: current names no bootable runner; seeded it from next ($runner)"
      fi
      if [ "$was" != "$runner" ]; then
        echo "install-microvm-$vm: next $was -> $runner"
        systemctl restart --no-block "research-vm-roll-retry-$vm.timer" \
          || echo "install-microvm-$vm: could not arm research-vm-roll-retry-$vm.timer; the path unit's trigger remains"
      fi
    '';
  };

  # ExecStopPost: a roll killed outright (SIGKILL skips its EXIT trap)
  # leaves the marker. Removed only while the roll lock is free: a busy
  # lock is a live roll (the other VM's), and the marker is its. Exits 0
  # either way: sparing a live roll's marker is this working, and a
  # failing ExecStopPost would fail the unit (a switch reports it failed).
  unmarkScript = pkgs.writeShellScript "research-vm-roll-unmark" ''
    ${pkgs.util-linux}/bin/flock -n /var/lib/research-vm-roll/roll.lock \
      ${pkgs.coreutils}/bin/rm -f /run/research-agent/rolling || true
  '';

  # G3 (§12.6): may the contract step (nixos-B) merge? Only when no MCP
  # process able to take the legacy path is alive, and none took it lately.
  protocheck = pkgs.writers.writePython3Bin "research-mcp-protocheck"
    { flakeIgnore = [ "E501" ]; } ''
    """research-mcp-protocheck: gate G3 of the egress-broker switchover.

    Passes (exit 0) only when
      1. every live research-agent MCP python process of this user has a
         protocol marker $XDG_RUNTIME_DIR/research-agent-mcp/<pid> holding
         exactly its own kernel start tick (written by the dual-mode
         server.py; a pre-pull process writes none; a missing, unreadable,
         malformed or mismatching marker fails),
      2. server.log (with its logrotate rotations .1 to .9) reaches back over
         the whole window and holds no `mode=legacy` dial inside it. The log
         is where research-agent's server.py writes it: $RESEARCH_AGENT_LOG,
         else $XDG_STATE_HOME/research-agent/server.log, else
         ~/.local/state/research-agent/server.log. Its lines are stamped in
         UTC with an explicit offset (`...Z`, research-agent 195477c on);
         the window is compared as instants, so a local clock change (DST)
         neither hides a dial nor fakes coverage. A stamped line without an
         offset has no known instant: it fails the check. Defense in depth:
         checks 1 and 4 do not depend on any log line surviving,
      3. the scraper microVM runs the code the host is switched to: the
         workspace source of its `booted`, `current` and `next` runners
         (its microvm state directory: what it booted, what its drained roll
         approved, what the switch staged) is one store path. broker-only
         sends every call through the broker, which must not meet an older
         scraper (a pre-broker one has a 64 KiB body cap and no nav gate);
         its drained roll may be deferred for a while,
      4. the research microVM runs the code the host is switched to, read
         the same way. Its guest code, scripts/.guest-protocol included (what
         the MCP's guest probe reads), is its /workspace share, not its
         runner closure. A guest still pre-broker makes every dial
         `mode=legacy reason=guest-pre-broker` now and fails every call
         closed under broker-only.
    Checks 3 and 4 read all six links once, resolve each source from the
    runner read then, and read the links again at the end: any change (a
    switch, a roll, a start outside the roll meanwhile) fails, so the pass
    describes one instant.
    Unreadable state fails closed. Run as jonathan.

    Known limitation: check 2 reads the log of G3's own environment. An MCP
    session started with its own RESEARCH_AGENT_LOG or XDG_STATE_HOME logs
    elsewhere, and its dials are not seen here; checks 1 and 4 still hold
    for it (a live legacy-capable process, a pre-broker guest).
    """
    import argparse
    import os
    import pwd
    import re
    import sys
    import time
    from datetime import datetime, timezone

    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--window-hours", type=float, default=24.0)
    args = ap.parse_args()

    # As jonathan or not at all: any other user scans its own processes and
    # an empty marker dir, and with RESEARCH_AGENT_LOG at the real log would
    # print PASS having examined nothing.
    try:
        want_uid = pwd.getpwnam("jonathan").pw_uid
    except KeyError:
        print("G3 FAIL: no user jonathan on this host")
        sys.exit(1)
    if os.geteuid() != want_uid:
        print(f"G3 FAIL: must run as jonathan (uid {want_uid}), not euid {os.geteuid()}")
        sys.exit(1)
    uid = want_uid
    rundir = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{uid}"
    markers = os.path.join(rundir, "research-agent-mcp")
    # The path research-agent's server.py (_default_log_path) writes; an
    # empty XDG_STATE_HOME counts as unset, as there.
    log = os.environ.get("RESEARCH_AGENT_LOG") or os.path.join(
        os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"),
        "research-agent", "server.log")
    failures = []
    passed = []
    examined = 0  # MCP processes of this user found, whatever their verdict

    # Checks 3 and 4 judge one instant: every runner link read now, once;
    # read again at the end (below).
    VMS = ("scraper", "research-agent")
    LINKS = ("booted", "current", "next")


    def link_path(vm, r):
        return f"/var/lib/microvms/{vm}/{r}"


    def read_links():
        out = {}
        for vm in VMS:
            for r in LINKS:
                path = link_path(vm, r)
                try:
                    out[(vm, r)] = os.path.join(os.path.dirname(path), os.readlink(path))
                except OSError as e:
                    out[(vm, r)] = f"<unreadable: {type(e).__name__}>"
        return out


    snapshot = read_links()


    def is_mcp(argv):
        if not argv or not os.path.basename(argv[0]).startswith(b"python"):
            return False
        if any(a.endswith(b"research-agent-mcp-bootstrap.py") for a in argv):
            return True
        return any(a == b"-m" and b == b"mcp_server.server" for a, b in zip(argv, argv[1:]))


    def start_ticks(pid):
        # Field 22 of /proc/<pid>/stat (clock ticks since boot); comm may
        # hold spaces and parens, so split after the last ')'. Same parse
        # as research-agent mcp_server/mcp_marker.py, which writes it.
        with open(f"/proc/{pid}/stat", encoding="ascii", errors="replace") as f:
            return int(f.read().rsplit(")", 1)[1].split()[19])


    for pid in sorted((p for p in os.listdir("/proc") if p.isdigit()), key=int):
        try:
            if os.stat(f"/proc/{pid}").st_uid != uid:
                continue
            with open(f"/proc/{pid}/cmdline", "rb") as f:
                argv = f.read().split(b"\0")
            if not is_mcp([a for a in argv if a]):
                continue
            examined += 1
            ticks = start_ticks(pid)
        except (FileNotFoundError, ProcessLookupError):
            continue  # gone: not live
        except (OSError, IndexError, ValueError) as e:
            # A process of this user we cannot read is not proven new.
            failures.append(f"pid {pid}: unreadable ({type(e).__name__}); cannot prove it is not legacy-capable")
            continue
        # Live only on an exact start-time match (fail closed): the
        # marker holds the start tick its writer read for itself, so a
        # reused PID or a rewritten marker cannot pass, whatever its mtime
        # or the wall clock says.
        marker = os.path.join(markers, pid)
        try:
            with open(marker, encoding="ascii") as f:
                recorded = int(f.read().strip())
        except FileNotFoundError:
            failures.append(f"pid {pid}: no protocol marker {marker} (pre-pull server.py, legacy-capable)")
            continue
        except (OSError, ValueError, UnicodeDecodeError) as e:
            failures.append(f"pid {pid}: marker {marker} unreadable or malformed ({type(e).__name__})")
            continue
        if recorded != ticks:
            failures.append(f"pid {pid}: marker {marker} records start tick {recorded}, process started at {ticks} (reused PID or stale marker)")
            continue
        passed.append(pid)


    # Instants, not wall-clock strings: lines are stamped in UTC with the
    # offset written out; the cutoff is an aware UTC datetime.
    def utc(dt):
        return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


    cutoff = datetime.fromtimestamp(time.time() - args.window_hours * 3600, timezone.utc)
    # A stamp is the date and time at the start of a line; the offset is
    # optional HERE so that a stamp without one is seen (and refused), not
    # skipped as an unstamped line.
    stamp = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?)(Z|[+-]\d\d:?\d\d)? ")
    legacy = re.compile(r"(^|\s)mode=legacy(\s|$)")
    oldest = None
    hits = []
    for path in [log] + [f"{log}.{i}" for i in range(1, 10)]:
        try:
            f = open(path, encoding="utf-8", errors="replace")
        except FileNotFoundError:
            continue
        naive = []
        with f:
            for line in f:
                m = stamp.match(line)
                if not m:
                    continue
                if not m.group(2):
                    naive.append(line.rstrip())
                    continue
                try:
                    ts = datetime.fromisoformat(m.group(1) + m.group(2))
                except ValueError:
                    naive.append(line.rstrip())
                    continue
                if oldest is None or ts < oldest:
                    oldest = ts
                if ts >= cutoff and legacy.search(line):
                    hits.append(f"{path}: {line.rstrip()}")
        if naive:
            failures.append(f"{path}: {len(naive)} line(s) stamped without a UTC offset (or unparseable), their instant unknown; first: {naive[0]}")
    if oldest is None or oldest > cutoff:
        failures.append(f"{log}: covers {'nothing' if oldest is None else 'only since ' + utc(oldest)}, not the whole {args.window_hours:g} h window (since {utc(cutoff)})")
    for h in hits:
        failures.append(f"mode=legacy dial inside the window: {h}")
    if oldest is not None and oldest <= cutoff and not hits:
        print(f"ok   server.log: no mode=legacy dial in the {args.window_hours:g} h window since {utc(cutoff)} ({log} and its rotations reach back to {utc(oldest)})")


    def workspace_src(vm, runner):
        # The store path <vm>'s <runner> mounts as /workspace (the research
        # VM's share is <src>, the scraper's <src>/scraper); the same
        # reading as the roll's src_of. Read through the runner the
        # snapshot holds, not the link: the link may have moved since.
        path = f"{link_path(vm, runner)}/share/microvm/virtiofs/workspace/source"
        target = snapshot[(vm, runner)]
        try:
            with open(f"{target}/share/microvm/virtiofs/workspace/source", encoding="utf-8") as f:
                parts = f.read().strip().split("/")
        except (OSError, UnicodeDecodeError) as e:
            return None, f"{path} unreadable ({type(e).__name__})"
        if len(parts) < 4 or parts[:3] != ["", "nix", "store"] or not parts[3]:
            return None, f"{path} names no store path"
        return "/".join(parts[:4]), None


    for vm, name, why in (
            ("scraper", "scraper", "the broker would meet an older scraper"),
            ("research-agent", "research VM", "its guest may still be pre-broker, and broker-only fails every dial to it closed")):
        booted, err_b = workspace_src(vm, "booted")
        current, err_c = workspace_src(vm, "current")
        nxt, err_n = workspace_src(vm, "next")
        if err_b or err_c or err_n:
            failures.append(f"{name}: cannot prove it runs current code: {err_b or err_c or err_n}")
        elif booted != current:
            failures.append(f"{name}: booted code {booted} != current {current} (its drained roll has not run; {why})")
        elif current != nxt:
            failures.append(f"{name}: current code {current} != next {nxt} (the switch staged code its drained roll has not approved; {why})")
        else:
            print(f"ok   {name} runs current code {current}")

    # The end of the one instant checks 3 and 4 describe.
    moved = [f"{vm}/{r} {snapshot[(vm, r)]} -> {now}"
             for (vm, r), now in read_links().items() if now != snapshot[(vm, r)]]
    if moved:
        failures.append(f"runner links changed during the check: {'; '.join(moved)} (run G3 again once switches and rolls are done)")

    for p in passed:
        print(f"ok   pid {p}: protocol marker present")
    for msg in failures:
        print(f"FAIL {msg}")
    # The count in both outcomes: 0 is legitimate, but a run that inspected
    # nothing must not read like one that inspected everything.
    print(f"examined {examined} MCP process(es) of uid {uid}")
    print("G3 PASS" if not failures else "G3 FAIL")
    sys.exit(1 if failures else 0)
  '';
in
{
  options.researchAgent = {
    slots = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2;
      description = ''
        Concurrent research VM slots: the MCP wrapper's RESEARCH_SLOTS, the
        slot files systemd-tmpfiles creates, and how many the drained roll
        locks. One value so the three never disagree.
      '';
    };
    legacyPaths = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Transition switch of the egress-broker switchover (research-agent
        docs/egress-broker.md §12.1), not a feature flag. true (expand):
        the research VM keeps its keyed API hosts, the scraper's :8123 and
        the scraper-token share next to the broker, and the era file says
        `legacy-ok`, so MCP processes running old code keep working.
        false (contract): broker only, era `broker-only`.
      '';
    };
    roll = {
      scraperQuietSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 300;
        description = ''
          Safety cap, not the criterion: how long the scraper roll holds
          every slot waiting for /health to report 0 open_sessions and 0
          pending_artifacts. A scraper that reported busy in that window
          gets every slot back and the roll defers (exit 0); one whose
          idleness could not be observed (no counters, /health unreachable
          or malformed) is restarted anyway. Also the retry interval of a
          deferred roll of either VM (research-vm-roll-retry-<vm>.timer).
        '';
      };
      slotWaitSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 600;
        description = ''
          How long the roll waits for slots runs still hold: one budget,
          counted from the start of the drain, for the wait on the other
          roll's lock (holding nothing), on the first busy slot (holding
          none) and on the rest (keeping those won).
          Past it every slot goes back and the roll defers (exit 0,
          retried after scraperQuietSeconds).
        '';
      };
      readyTimeoutSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 600;
        description = ''
          Ceiling on a drained restart: how long after it the roll keeps
          every slot and the marker while the VM is not ready (systemd's
          Restart= may retry a start meanwhile). Past it, or as soon as the
          unit has failed for good, the roll releases both, notifies and
          exits 1, and the VM's watchdog takes over.
        '';
      };
    };
  };

  config = {
    # The MCP wrapper is a pre-built package (overlays/research-agent-mcp.nix)
    # that cannot read this option, so it carries its own `slots`; refuse a
    # build where the two disagree, or the roll would lock fewer slots than
    # the MCP dials.
    assertions = [{
      assertion = pkgs.research-agent-mcp.slots == config.researchAgent.slots;
      message = "researchAgent.slots (${toString config.researchAgent.slots}) != research-agent-mcp's slots (${toString pkgs.research-agent-mcp.slots}): set both, in overlays/source-mcp-servers.nix and here";
    } {
      # The longest a call queued behind a roll waits: the slot wait, the
      # scraper's idle wait, the restart's ceiling, plus a minute for the
      # last readiness probe and the restart job. Under the MCP's 1800 s.
      assertion = cfg.roll.slotWaitSeconds + cfg.roll.scraperQuietSeconds + cfg.roll.readyTimeoutSeconds + 60 < 1800;
      message = "researchAgent.roll: slotWaitSeconds + scraperQuietSeconds + readyTimeoutSeconds (${toString (cfg.roll.slotWaitSeconds + cfg.roll.scraperQuietSeconds + cfg.roll.readyTimeoutSeconds)} s) + 60 must stay under the MCP's 1800 s slot wait";
    }];

    # Read first by the dual-mode MCP server (§12.4): `legacy-ok` admits
    # the legacy protocol, `broker-only` refuses it whatever the broker's
    # state. A deploy-state fact, root-owned, never a liveness probe.
    # A copied regular file, not the default /etc/static symlink: the
    # server opens it O_NOFOLLOW, and a symlink reads as `era-unreadable`,
    # failing every dial closed.
    environment.etc."research-agent/egress-era" = {
      text = if cfg.legacyPaths then "legacy-ok" else "broker-only";
      mode = "0444";
    };

    environment.systemPackages = [ protocheck ];

    # Rotation of research-agent's server.log, which every MCP process
    # (one per Claude Code session) appends to and none rotates: its
    # WatchedFileHandler reopens the path on the next record once this has
    # renamed it. G3's log check reads server.log and .1 to .9, so plain
    # numbered renames, uncompressed: no dateext, no compress. nocreate:
    # the next record creates the file; a `create` here would race the
    # writers' own reopen of the same path.
    services.logrotate.settings.research-agent-server-log = {
      files = "/home/jonathan/.local/state/research-agent/server.log";
      su = "jonathan users";
      size = "20M";
      rotate = 9;
      compress = false;
      dateext = false;
      create = false;
      missingok = true;
      notifempty = true;
    };

    # The slot files, owned by jonathan (see open_slot above). `d` on the
    # two dirs keeps the chain jonathan's on a fresh host instead of
    # letting tmpfiles create a missing parent as root; the modes are what
    # the live host already has.
    systemd.tmpfiles.rules = [
      "d /home/jonathan/.cache 0755 jonathan users -"
      "d ${lockDir} 0700 jonathan users -"
    ] ++ map (i: "f ${lockDir}/agent.lock.${toString i} 0600 jonathan users -")
      (lib.range 0 (cfg.slots - 1))
    # `current` and `booted` can name runners the system profile no longer
    # holds (`current` lags until the roll; `booted` until the restart).
    # Indirect GC roots, as /nix/var/nix/gcroots/auto's: a link to a link
    # outside the store roots what that link names, whatever it is now.
    ++ [ "d /nix/var/nix/gcroots/microvm 0755 root root -" ]
    ++ lib.concatMap (vm: map (l: "L+ /nix/var/nix/gcroots/microvm/${vm}-${l} - - - - /var/lib/microvms/${vm}/${l}")
      [ "current" "booted" ]) vms;

    microvm.vms = lib.genAttrs vms (_: { restartIfChanged = false; });

    systemd.services = {
      # nixpkgs runs logrotate.service with ProtectHome=true: /home is
      # inaccessible to it, so the server.log stanza above fails its stat
      # (EACCES, which missingok does not cover), the unit fails every hour
      # and nothing rotates. An empty /home with only that directory bound
      # in instead (`-`: a host where it does not exist yet still starts the
      # unit, and missingok skips the stanza).
      logrotate.serviceConfig = {
        ProtectHome = lib.mkForce "tmpfs";
        BindPaths = [ "-/home/jonathan/.local/state/research-agent" ];
      };
      "research-vm-roll@" = {
        description = "Drained restart of microVM %i";
        # After the switch's re-link of `next`: a run started with it
        # (microvms.target wants both) sees the new `next`.
        after = [ "install-microvm-%i.service" ];
        # A running roll holds every slot and may be mid-restart: a switch
        # must not kill it.
        restartIfChanged = false;
        unitConfig.StartLimitIntervalSec = 0;
        serviceConfig = {
          # exec, not oneshot: the instances are wanted by microvms.target,
          # and a switch's start of that target must not wait for an idle
          # window.
          Type = "exec";
          User = "root";
          ExecStart = "${rollScript}/bin/research-vm-roll %i";
          ExecStopPost = "${unmarkScript} %i";
          StateDirectory = "research-vm-roll";
          StateDirectoryMode = "0700";
          RuntimeDirectory = "research-vm-roll/%i";
          RuntimeDirectoryMode = "0700";
        };
      };
    } // lib.genAttrs (map (vm: "research-vm-roll@${vm}") vms) (_: {
      overrideStrategy = "asDropin";
      # Every switch starts microvms.target, which re-runs install-microvm
      # (the re-link of `next`) and then this. Needed at the switch that
      # introduces the path units below: they may start watching after
      # that switch's re-link already happened.
      wantedBy = [ "microvms.target" ];
    }) // lib.genAttrs (map (vm: "install-microvm-${vm}") vms) (name:
      let
        vm = lib.removePrefix "install-microvm-" name;
        guest = config.microvm.vms.${vm}.config.config;
      in {
        # Stage the switch's runner as `next`; only the roll moves
        # `current` (installScript above).
        script = lib.mkForce
          "${installScript}/bin/research-vm-install ${vm} ${guest.microvm.declaredRunner} ${guest.system.build.toplevel}";
      });

    systemd.paths = lib.genAttrs (map (vm: "research-vm-roll-${vm}") vms) (name:
      let vm = lib.removePrefix "research-vm-roll-" name; in {
        wantedBy = [ "paths.target" ];
        pathConfig = {
          Unit = "research-vm-roll@${vm}.service";
          # The switch re-links `next`. Watch the state DIRECTORY, not
          # `next`: on a symlink, PathChanged triggers only for events
          # on the followed target (systemd src/core/path.c, primary_wd),
          # and a re-link replaces the link without touching any target.
          # The directory also changes on every VM start (`booted`,
          # sockets), so a start outside the roll that left `booted` !=
          # `current` is caught too; the rest end at "not needed".
          PathChanged = "/var/lib/microvms/${vm}";
        };
      });

    # Retry for a deferred roll (a slot held past slotWaitSeconds, the
    # scraper busy for the whole cap, the research VM waiting for the
    # scraper to run its code, the VM starting or stopping outside the
    # roll, `next` moving during 3 rolls), and the installer's nudge when a
    # switch changes `next` (a roll running then may be past its last
    # look). Not wanted by anything: only the roll and the installer arm it
    # (`systemctl restart` re-arms OnActiveSec), so an idle host runs no
    # periodic checks.
    systemd.timers = lib.genAttrs (map (vm: "research-vm-roll-retry-${vm}") vms) (name:
      let vm = lib.removePrefix "research-vm-roll-retry-" name; in {
        description = "Retry a deferred drained roll of microVM ${vm}";
        timerConfig = {
          OnActiveSec = "${toString cfg.roll.scraperQuietSeconds}s";
          AccuracySec = "1s";
          Unit = "research-vm-roll@${vm}.service";
        };
      });

    # Notifications: root writes a timestamp, the user session shows it
    # (same channel as the watchdogs' give-up notice).
    systemd.user.paths = lib.genAttrs (map (vm: "research-vm-roll-notify-${vm}") vms) (name:
      let vm = lib.removePrefix "research-vm-roll-notify-" name; in {
        wantedBy = [ "default.target" ];
        pathConfig.PathChanged = "/run/microvm-healthcheck-notify/roll-${vm}";
      });
    systemd.user.services = lib.genAttrs (map (vm: "research-vm-roll-notify-${vm}") vms) (name:
      let vm = lib.removePrefix "research-vm-roll-notify-" name; in {
        description = "Desktop notification: drained roll of microVM ${vm} is stuck";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = pkgs.writeShellScript "research-vm-roll-notify-${vm}" ''
            ${pkgs.libnotify}/bin/notify-send -u critical "${vm} VM roll stuck" \
              "A drained restart of ${vm} did not complete: the VM did not come back (its watchdog has it now), the roll is pending past 24 h, or a slot file is wrong. Inspect: journalctl -u research-vm-roll@${vm}.service"
          '';
        };
      });
  };
}
