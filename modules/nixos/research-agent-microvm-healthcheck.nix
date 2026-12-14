{ config, lib, pkgs, ... }:

let
  # Host-key types the guest actually serves, read from the guest's own
  # sshd config so the probe can never drift from it.
  #
  # Why this is derived rather than written literally: `ssh-keyscan` with
  # no -t scans rsa, ecdsa AND ed25519. This guest is configured with an
  # ed25519 host key only, so two of those three scans can never succeed
  # — and they do not fail fast, they hang until -T expires, taking the
  # whole probe's exit status with them. Measured on the live host
  # 2026-07-31, idle VM, no restarts in the window:
  #
  #     ssh-keyscan -t ed25519 -T 10   18/20 ok    17-44 ms
  #     ssh-keyscan (default)  -T 10   12/20 ok    ~1 s ok / 10 s timeout
  #     ssh-keyscan -t rsa     -T 5     0/5        (no such host key)
  #     ssh-keyscan -t ecdsa   -T 5     0/5        (no such host key)
  #
  # A plain TCP connect + banner read succeeded 15/15 in the same window,
  # so the guest was healthy throughout; only the multi-type scan failed.
  # At a ~40% per-probe false-failure rate, one probe per minute and a
  # 3-strike threshold, the arithmetic predicts ~30 spurious restarts per
  # day. Observed: 35-49/day, every day from 2026-07-23 to 2026-07-31
  # (321 restarts in 8 days), including 14 overnight on 2026-07-29 when
  # zero research calls ran. Each one killed any in-flight research call.
  #
  # The 2026-07-30 fix raised -T 5 to -T 10 on the theory that the probe
  # was merely slow. It is not slow, it hangs: at -T 30 the same failures
  # reappear at 30 s. Constraining the key type is the actual fix.
  guestHostKeyTypes =
    map (k: k.type)
      config.microvm.vms.research-agent.config.config.services.openssh.hostKeys;
  # Empty hostKeys would render `-t ${keyscanTypes}` as `-t ` (two
  # spaces), which bash tokenises to `-t -p 2223 ...` — ssh-keyscan
  # then treats "-p" as the requested key type ("Unknown key type") and
  # every probe fails unconditionally, silently reinstating the exact
  # 35-49/day restart burst this module was added to eliminate. Fail
  # evaluation so a future config edit that empties hostKeys is caught
  # at build time, not at 3am on a healthy VM.
  keyscanTypes =
    if guestHostKeyTypes == []
    then throw "research-agent-microvm-healthcheck: guest has no ssh hostKeys — probe would spin forever; add at least one key or remove this watchdog"
    else lib.concatStringsSep "," guestHostKeyTypes;
in
# Host-side liveness watchdog for microvm@research-agent.service.
#
# Why this exists: research-agent's microvm has been observed entering
# emergency mode after a guest warm-reboot. qemu's `-no-reboot` reliably
# catches ACPI-path reboots but not triple-fault reboots (kernel cmdline
# `reboot=t`) on the microvm machine type — the guest CPUs warm-reset
# while the qemu process keeps running, then the second boot's PCI
# enumeration fails on the microvm chassis (no ACPI tables → no host
# bridge re-init) and `/dev/disk/by-label/nix-store` never materializes
# → 1m30s wait → emergency shell. sshd never starts; the host MCP
# server sees `kex_exchange_identification: Connection reset by peer`
# ~75s after every research() call (qemu user-mode SLIRP SYN-retransmit
# window). The systemd unit's `Restart=always` doesn't fire because
# qemu itself is alive.
#
# This watchdog probes sshd inside the guest once per minute via
# `ssh-keyscan` (no auth, no key material, just the protocol banner)
# and restarts microvm@research-agent.service after 3 consecutive
# failures. Cooldown gate prevents thrash if a restart fails to fix
# the issue.
#
# Give-up latch: restarting can only fix transient wedges. If two
# consecutive watchdog restarts both fail to bring sshd back, the
# breakage is persistent (bad deploy, qemu bug, corrupted state) and
# further restarts just burn a host core per boot attempt — exactly
# what happened 2026-06-04..05, when the microvm-nix#171 DSDT bug
# wedged every boot pre-init and the watchdog restart-looped a
# CPU-pinning guest 62×/6h in silence. After GIVEUP_AFTER fruitless
# restarts the watchdog stops restarting, latches gave-up state in
# /run, and fires a critical desktop notification (flag file +
# PathChanged user unit — same pattern as nixos-auto-deploy.nix). A
# later successful probe (e.g. operator restart or fixed deploy)
# clears the latch and re-arms everything automatically.
#
# Offline gate: a probe failure while the HOST has no DNS is not
# counted at all; restarting or latching would manufacture a false
# outage out of a missing WiFi. It was introduced (2026-07-07) when the
# guest's egress-init held sshd back until DNS worked. Since 2026-10
# the guest no longer waits for DNS before sshd (egress is filled per
# lookup, research-agent-egress.nix), so the gate is now only
# precautionary and could be dropped like the scraper twin's.
# NOTE: the scraper twin deliberately has NO such gate — its sshd has
# no egress dependency, so offline cannot cause a false probe failure
# there and the gate would only mask real breakage. See the divergence
# note in scraper-microvm-healthcheck.nix before "syncing" the twins.
#
# Defense-in-depth: this is the safety net. The microvm config remains
# the primary path; if it boots and stays healthy, this script is a
# no-op forever (just one journal line per minute saying "ok").
{
  systemd.tmpfiles.rules = [
    "d /run/research-agent-healthcheck 0700 root root -"
    # Liveness-heartbeat dir. The research-agent MCP (running as jonathan)
    # touches /run/research-agent/active while a research call is dialing
    # the VM; this root watchdog reads its mtime to tell "busy" from
    # "dead". Owned by jonathan so the MCP can write; the watchdog only
    # reads. tmpfs (/run) — cleared on host reboot, which is correct (a
    # fresh boot has no in-flight call). Threat model: any process running
    # as jonathan could re-touch this file to suppress recovery — accepted
    # on single-user dellan (such a process could DoS the VM directly);
    # re-evaluate if this host ever becomes multi-user.
    "d /run/research-agent 0755 jonathan users -"
    # Persistent wedge snapshots (guest console captured by the watchdog
    # the instant it detects a wedge, before the recovery restart). Under
    # /var/lib so they survive a host reboot; the watchdog prunes to the
    # newest 20. root-only (guest console can contain arbitrary output).
    "d /var/lib/research-agent/wedge-logs 0700 root root -"
    # Notify flag files live in a world-readable dir (separate from the
    # 0700 state dir) so the user-session path unit can inotify-watch
    # them. Shared by both microvm watchdogs; created by whichever
    # module lands first (tmpfiles dedupes identical rules).
    "d /run/microvm-healthcheck-notify 0755 root root -"
  ];

  systemd.services.research-agent-healthcheck = {
    description = "Probe research-agent microvm sshd and restart on persistent failure";
    # `simple` would be wrong — the script runs to completion and exits.
    # Timer re-arms it. Restart=no so a single probe-script bug doesn't
    # turn into a restart loop on top of the restart-loop guard inside.
    serviceConfig = {
      Type = "oneshot";
      # systemctl restart of the microvm unit requires root.
      User = "root";
      # Bound the oneshot's wall time. Even with --no-block on the
      # restart call, ssh-keyscan + systemctl probes should finish
      # well under 30s. Stuck script ≠ stuck watchdog — fail fast,
      # next timer tick retries.
      TimeoutStartSec = "30s";
    };
    path = [ pkgs.openssh pkgs.systemd pkgs.coreutils pkgs.getent pkgs.bash pkgs.util-linux ];
    script = import ../../lib/script.nix ./research-agent-healthcheck.sh {
      keyscanTypes = keyscanTypes;
    };
  };

  # Desktop notification chain for the give-up latch. Same flag-file +
  # PathChanged pattern as nixos-auto-deploy.nix: the root watchdog
  # touches the flag, the user-session path unit fires notify-send on
  # the session bus. PathChanged (not PathExists) so the flag can
  # persist without retrigger-looping.
  systemd.user.paths.research-agent-healthcheck-notify = {
    wantedBy = [ "default.target" ];
    pathConfig.PathChanged = "/run/microvm-healthcheck-notify/research-agent";
  };
  systemd.user.services.research-agent-healthcheck-notify = {
    description = "Desktop notification: research-agent microvm watchdog gave up";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "research-agent-healthcheck-notify" ''
        ${pkgs.libnotify}/bin/notify-send -u critical "research-agent VM DOWN" \
          "Watchdog gave up after repeated fruitless restarts. Inspect: journalctl -u microvm@research-agent.service — recover: sudo systemctl restart microvm@research-agent.service (watchdog re-arms on recovery)."
      '';
    };
  };

  systemd.timers.research-agent-healthcheck = {
    description = "Periodic liveness probe for research-agent microvm sshd";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # 5-min boot delay so the VM has a fair chance to come up on a
      # cold start before the first probe fires.
      OnBootSec = "5min";
      OnUnitActiveSec = "1min";
      # Persistent=false: missed timers (suspend, host downtime) should
      # not all fire at once on resume — a single probe is enough.
      Persistent = false;
      Unit = "research-agent-healthcheck.service";
    };
  };
}
