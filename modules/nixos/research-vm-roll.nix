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
#            runner (a first install, a runner gone) and, for the research
#            VM, the scraper's `current` mounts the same code (the order
#            below; its installer runs after the scraper's); left unseeded,
#            the roll approves it once the scraper runs that code, and starts
#            the VM whose start found no runner. A changed `next`, or a seed
#            left to the roll, arms research-vm-roll-retry-<vm>.timer.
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
# research-vm-<vm>-{current,booted}-src pin that too: every roll run, the
# first thing it does, whatever it then finds to do (a stopped VM has no
# `booted`, and its next start boots `current`).
#
# The roll, research-vm-roll@<vm>:
#   1. need:    `next` != `current`, or the VM active and `booted` !=
#               `current`. A VM starting or stopping outside the roll
#               defers (below); a stopped one is left alone: its next start
#               boots `current`, and the path unit runs the roll after it.
#               Unless `current` names no bootable runner (the installer
#               left the seed to the roll): that one is approved as below;
#               One that runs no guest (failed, or between two of Restart='s
#               attempts) has nothing to drain and no start of the roll's
#               to wait for: the roll approves `next` all the same (order,
#               drain, mark, promote, below) and starts nothing; its next
#               start (Restart=, its watchdog, an operator) boots it. Else a
#               revert of a runner that cannot start never lands: every
#               start boots that runner again. A stopped VM whose last start
#               was refused for want of a bootable runner (ConditionResult
#               no) is started once its `current` is approved;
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
#               before that); the scraper's watchdog probes /health as well
#               as sshd, so it recovers what this readiness check gave up
#               on. Every give-up arms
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
    text = import ../../lib/script.nix ./research-vm-roll.sh {
      inherit lockDir;
      slots = toString cfg.slots;
      quietSeconds = toString cfg.roll.scraperQuietSeconds;
      readyTimeoutSeconds = toString cfg.roll.readyTimeoutSeconds;
      slotWaitSeconds = toString cfg.roll.slotWaitSeconds;
      hostKey = config.age.secrets.research-agent-host-key.path;
    };
  };

  # install-microvm-<vm>'s script (microvm.nix's re-links `current`, which
  # would boot the switch's runner at the VM's next start, whoever starts
  # it): stage the runner as `next`; `current` only when it names no
  # bootable runner (first install, or its runner gone), and for the
  # research VM only onto the code the scraper's `current` mounts. A changed
  # `next` arms the roll's retry timer: a roll running now (whose unit a
  # start does not re-run) may already have made its last check; so does a
  # seed left to the roll.
  installScript = pkgs.writeShellApplication {
    name = "research-vm-install";
    runtimeInputs = with pkgs; [ coreutils systemd ];
    text = builtins.readFile ./research-vm-install.sh;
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
    { flakeIgnore = [ "E501" ]; } (builtins.readFile ./research-mcp-protocheck.py);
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
      } // lib.optionalAttrs (vm == "research-agent") {
        # The research VM's seed reads the scraper's `current`: the
        # scraper's installer first (a first install seeds both, in order).
        wants = [ "install-microvm-scraper.service" ];
        after = [ "install-microvm-scraper.service" ];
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
