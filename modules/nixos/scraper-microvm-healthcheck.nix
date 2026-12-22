{ config, lib, pkgs, ... }:

let
  # The guest's own host-key types. A bare ssh-keyscan also probes rsa and
  # ecdsa, which this guest does not serve; those hang until -T and fail the
  # probe.
  guestHostKeyTypes =
    map (k: k.type)
      config.microvm.vms.scraper.config.config.services.openssh.hostKeys;
  # An empty list renders `-t -p ...`, and every probe fails with
  # "Unknown key type '-p'". Fail evaluation instead.
  keyscanTypes =
    if guestHostKeyTypes == []
    then throw "scraper-microvm-healthcheck: guest has no ssh hostKeys — probe would spin forever; add at least one key or remove this watchdog"
    else lib.concatStringsSep "," guestHostKeyTypes;
in
# Host-side liveness watchdog for microvm@scraper.service, the twin of
# research-agent-microvm-healthcheck.nix. Separate units, so a restart targets
# only the VM in trouble.
#
# The probe is ssh-keyscan, not curl on :8123, because the HTTP endpoint needs a
# bearer the watchdog must not read. It checks the VM, not the HTTP path.
#
# No host-offline gate, unlike the twin: the probe is loopback-only and sshd has
# no network dependency, so a gate would only mask real failures while offline.
{
  systemd.tmpfiles.rules = [
    "d /run/scraper-healthcheck 0700 root root -"
    # Shared flag dir; same rule as in research-agent-microvm-healthcheck.nix.
    "d /run/microvm-healthcheck-notify 0755 root root -"
  ];

  systemd.services.scraper-healthcheck = {
    description = "Probe scraper microvm sshd and restart on persistent failure";
    serviceConfig = {
      Type = "oneshot";
      # systemctl restart of the microvm unit requires root.
      User = "root";
      # A stuck script fails fast and the next tick retries.
      TimeoutStartSec = "30s";
    };
    path = [ pkgs.openssh pkgs.systemd pkgs.coreutils ];
    script = import ../../lib/script.nix ./scraper-healthcheck.sh {
      keyscanTypes = keyscanTypes;
    };
  };

  # Give-up notification: flag file + PathChanged user unit, as in the
  # research-agent twin.
  systemd.user.paths.scraper-healthcheck-notify = {
    wantedBy = [ "default.target" ];
    pathConfig.PathChanged = "/run/microvm-healthcheck-notify/scraper";
  };
  systemd.user.services.scraper-healthcheck-notify = {
    description = "Desktop notification: scraper microvm watchdog gave up";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "scraper-healthcheck-notify" ''
        ${pkgs.libnotify}/bin/notify-send -u critical "scraper VM DOWN" \
          "Watchdog gave up after repeated fruitless restarts. Inspect: journalctl -u microvm@scraper.service — recover: sudo systemctl restart microvm@scraper.service (watchdog re-arms on recovery)."
      '';
    };
  };

  systemd.timers.scraper-healthcheck = {
    description = "Periodic liveness probe for scraper microvm sshd";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Lets a cold-started VM come up before the first probe.
      OnBootSec = "5min";
      OnUnitActiveSec = "1min";
      Persistent = false;
      Unit = "scraper-healthcheck.service";
    };
  };
}
