{ config, lib, pkgs, ... }:

let
  # Same derivation as the research-agent twin, and for the same reason:
  # this guest serves an ed25519 host key only, so a bare `ssh-keyscan`
  # also probes rsa and ecdsa, which hang until -T and intermittently
  # fail the whole probe. See the long comment in
  # research-agent-microvm-healthcheck.nix for the measurements — the
  # research-agent VM was restarting 35-49x/day on false failures.
  #
  # This twin's symptom was milder (the earlier -T 5 -> -T 10 bump was
  # made *because of* this probe's flakiness) but the defect is
  # identical, so it is fixed identically rather than left to resurface.
  guestHostKeyTypes =
    map (k: k.type)
      config.microvm.vms.scraper.config.config.services.openssh.hostKeys;
  # See research-agent-microvm-healthcheck.nix for the reasoning: an
  # empty list renders `-t ${keyscanTypes}` as `-t ` and every probe
  # then fails with "Unknown key type '-p'", silently reintroducing the
  # bug this module fixes. Fail eval instead.
  keyscanTypes =
    if guestHostKeyTypes == []
    then throw "scraper-microvm-healthcheck: guest has no ssh hostKeys — probe would spin forever; add at least one key or remove this watchdog"
    else lib.concatStringsSep "," guestHostKeyTypes;
in
# Host-side liveness watchdog for microvm@scraper.service.
#
# Mirrors research-agent-microvm-healthcheck.nix. Probes the scraper VM's
# sshd on host port 2225 once per minute via `ssh-keyscan` (no auth, no
# known_hosts mutation — just protocol banner), and its API's /health on
# host port 8123, and restarts microvm@scraper.service after 3
# consecutive failures of either. Cooldown gate
# prevents thrash if a restart fails to fix the issue.
#
# Why a separate watchdog from research-agent's:
#   - Independent failure domains. The scraper VM runs a fresh chromium
#     per request and is the much heavier workload — more likely to wedge
#     under memory pressure (MemoryMax=2G in scraper-microvm.nix) than the
#     agent VM is.
#   - One unit per VM keeps the systemctl-restart action target-precise.
#     A combined watchdog would either restart both VMs on either VM's
#     trouble or skew the timer cadence.
#
# Probe: ssh-keyscan against :2225 (VM userspace alive) AND GET /health on
# :8123 answering status ok. /health needs no bearer (the watchdog must NOT
# read it — its job is liveness, not auth-correctness), and it is what the
# drained roll (research-vm-roll.nix) waits for after a restart: a roll that
# gives up on an unready scraper hands it to this watchdog, so an API that
# is down while sshd answers must count as a failed probe here too.
#
# Give-up latch + desktop notification: mirrors
# research-agent-microvm-healthcheck.nix — after GIVEUP_AFTER
# consecutive fruitless restarts the watchdog stops restarting,
# latches gave-up in /run, and fires a critical notification via the
# flag-file + PathChanged user-unit chain. A later healthy probe
# clears the latch and re-arms.
#
# INTENTIONAL DIVERGENCE from the research-agent twin: this watchdog has
# NO host-offline gate. The research-agent gate dates from when that
# guest held sshd back until DNS worked (egress-init, removed 2026-10),
# so a host without network meant a probe that failed "legitimately"
# and self-healed — restarting there was harmful noise. The scraper guest's sshd has no such network
# dependency and the ssh-keyscan probe is loopback-only, so a probe
# failure here means the VM itself is unhealthy REGARDLESS of host
# connectivity, and restarting is exactly right. Porting the offline
# gate here would only mask real failures while offline. Keep the twins
# different on purpose; revisit only if scraper sshd ever grows a
# network-gated dependency.
#
# Defense-in-depth: this is the safety net. The microvm config remains
# the primary path; if it boots and stays healthy, this script is a no-op
# forever (just one journal line per minute saying "ok").
{
  systemd.tmpfiles.rules = [
    "d /run/scraper-healthcheck 0700 root root -"
    # Shared world-readable flag dir for watchdog notifications; same
    # rule as in research-agent-microvm-healthcheck.nix.
    "d /run/microvm-healthcheck-notify 0755 root root -"
  ];

  systemd.services.scraper-healthcheck = {
    description = "Probe scraper microvm sshd and /health and restart on persistent failure";
    serviceConfig = {
      Type = "oneshot";
      # systemctl restart of the microvm unit requires root.
      User = "root";
      # Bound the oneshot's wall time. Stuck script != stuck watchdog —
      # fail fast, next timer tick retries.
      TimeoutStartSec = "30s";
    };
    path = [ pkgs.openssh pkgs.systemd pkgs.coreutils pkgs.curl pkgs.jq pkgs.util-linux ];
    script = import ../../lib/script.nix ./scraper-healthcheck.sh {
      keyscanTypes = keyscanTypes;
      scraperReady = builtins.readFile ./scraper-ready.sh;
    };
  };

  # Desktop notification chain for the give-up latch — flag-file +
  # PathChanged user-unit pattern, mirroring the research-agent twin.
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
    description = "Periodic liveness probe for scraper microvm sshd and /health";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # 5-min boot delay so the VM has a fair chance to come up on a
      # cold start before the first probe fires.
      OnBootSec = "5min";
      OnUnitActiveSec = "1min";
      Persistent = false;
      Unit = "scraper-healthcheck.service";
    };
  };
}
