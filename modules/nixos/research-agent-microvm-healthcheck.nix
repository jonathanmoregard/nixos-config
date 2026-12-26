{ config, lib, pkgs, ... }:

let
  # Host-key types the guest serves, read from its own sshd config. ssh-keyscan
  # without -t also scans rsa and ecdsa, which this guest does not serve, and
  # those scans hang until -T instead of failing fast, failing the whole probe.
  guestHostKeyTypes =
    map (k: k.type)
      config.microvm.vms.research-agent.config.config.services.openssh.hostKeys;
  # Empty hostKeys would render `-t -p 2223 ...`, so ssh-keyscan would take "-p"
  # as the key type and every probe would fail. Fail evaluation instead.
  keyscanTypes =
    if guestHostKeyTypes == []
    then throw "research-agent-microvm-healthcheck: guest has no ssh hostKeys — probe would spin forever; add at least one key or remove this watchdog"
    else lib.concatStringsSep "," guestHostKeyTypes;
in
# Host-side liveness watchdog for microvm@research-agent.service: restarts the
# VM when its sshd stops answering, and stops with a desktop notification after
# GIVEUP_AFTER fruitless restarts. A guest triple-fault reboot (`reboot=t`)
# slips past qemu's -no-reboot: qemu keeps running, the second boot never finds
# /dev/disk/by-label/nix-store and drops to an emergency shell, and
# Restart=always never fires. Failures while the host is offline are not
# counted, only as a precaution (the guest's sshd does not wait for DNS); the
# scraper twin has no such gate.
{
  systemd.tmpfiles.rules = [
    "d /run/research-agent-healthcheck 0700 root root -"
    # Heartbeat dir: the research-agent MCP (as jonathan) touches
    # /run/research-agent/active while a call dials the VM, and the watchdog
    # reads its mtime to tell busy from dead. Any process running as jonathan
    # can suppress recovery this way; acceptable on a single-user host.
    "d /run/research-agent 0755 jonathan users -"
    # Wedge snapshots: under /var/lib to survive a host reboot; root-only, since
    # the guest console can contain anything.
    "d /var/lib/research-agent/wedge-logs 0700 root root -"
    # Notify flags sit outside the 0700 state dir so the user-session path unit
    # can watch them. Shared by both microvm watchdogs; tmpfiles dedupes
    # identical rules.
    "d /run/microvm-healthcheck-notify 0755 root root -"
  ];

  systemd.services.research-agent-healthcheck = {
    description = "Probe research-agent microvm sshd and restart on persistent failure";
    serviceConfig = {
      Type = "oneshot";
      # systemctl restart of the microvm unit requires root.
      User = "root";
      # A stuck script fails fast and the next tick retries.
      TimeoutStartSec = "30s";
    };
    path = [ pkgs.openssh pkgs.systemd pkgs.coreutils pkgs.getent pkgs.bash ];
    script = import ../../lib/script.nix ./research-agent-healthcheck.sh {
      keyscanTypes = keyscanTypes;
    };
  };

  # Give-up notification: the root watchdog touches the flag and this user path
  # unit runs notify-send on the session bus, as in nixos-auto-deploy.nix.
  # PathChanged, not PathExists, so the flag can persist without retriggering.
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
      # Lets a cold-started VM come up before the first probe.
      OnBootSec = "5min";
      OnUnitActiveSec = "1min";
      # Missed ticks (suspend, host downtime) should not all fire on resume.
      Persistent = false;
      Unit = "research-agent-healthcheck.service";
    };
  };
}
