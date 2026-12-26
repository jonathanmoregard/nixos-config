# Aggregator ingest: one systemd user timer running `aggregator ingest --all`,
# which walks every source with per-source failure isolation.
#
# The unit runs the store path built by overlays/aggregator.nix from the rev in
# flake.lock, never code under /home/ (tests/base.nix asserts this). It does
# not use the aggregator's own home-manager module, which wires one unit per
# source.
#
# The `gh` on PATH is the fail-closed App host-token wrapper
# (home/gh-host-token.nix). Do not export GH_TOKEN here: the wrapper passes an
# explicit token through, so a copy would shadow the rotating one.
#
# No agenix secret for ticktick: it reads TICKTICK_ACCESS_TOKEN from
# ~/.config/todo/env, which its OAuth refresh rewrites, and
# checks.x86_64-linux.secrets-no-dead-credentials fails if one is declared.
#
# Two failure channels with disjoint coverage:
#   1. The failure record (ExecStopPost): the unit failed before producing a
#      run report (no CA bundle, timeout, OOM kill).
#   2. AGGREGATOR_NOTIFY_COMMAND, the aggregator's own notifier: a run that
#      exits 0 but has something to say, such as a stale export archive. It
#      is not deduplicated, so a stale archive toasts on every tick.
# A run that ends with errors exits 3 and fires both.
{ config, pkgs, lib, ... }:
let
  aggregatorBin = lib.getExe pkgs.aggregator;

  # Absolute: the aggregator resolves it with shutil.which() on every run, and an
  # unresolvable program is a run error. An empty value is a config error, not "off".
  notifyCommand = "${pkgs.libnotify}/bin/notify-send";

  # The /etc bundle, not pkgs.cacert's: security.pki builds it including
  # security.pki.certificateFiles, which a store path would drop.
  caBundle = "/etc/ssl/certs/ca-bundle.crt";

  # Fail-closed App-token `gh` wrapper, shared with the interactive shell
  # (home/jonathan.nix) so both apply the same freshness rule.
  ghApp = (import ../../home/gh-host-token.nix { inherit pkgs; }).gh;

  unitFailure = import ../../lib/unit-failure.nix { inherit pkgs; };

  # Both timers fire in the same second on resume, when the host token has
  # expired. Ordering, not Requires: a failed mint must not stop the local
  # sources. Hosts without the broker have no such unit.
  brokerOnHost = config.services.githubAppBroker.enable;
  tokenUnit = lib.optional brokerOnHost "gh-token.service";

  ingestScript = pkgs.writeShellApplication {
    name = "aggregator-ingest";
    # `gh` is the App-token wrapper, never pkgs.gh: tests/base.nix runs it without
    # a host token and requires the refusal. `bash` for the network-wait probe's
    # /dev/tcp connect under `timeout`, which needs a program, not a builtin.
    runtimeInputs = [ ghApp pkgs.coreutils pkgs.libnotify pkgs.bash ];
    text = import ../../lib/script.nix ./aggregator-ingest.sh {
      aggregatorBin = lib.escapeShellArg aggregatorBin;
    };
  };
in
{
  systemd.user.services.aggregator-ingest = {
    description = "Aggregator: all-sources ingest";
    wants = tokenUnit;
    after = tokenUnit;
    # A switch must not restart this unit: restarting a running oneshot kills it,
    # and switch-to-configuration then waits for the whole new run. Skipped, the
    # in-flight run finishes and the next tick runs the new closure.
    restartIfChanged = false;
    environment = {
      # Presence installs the aggregator's notifier; the value names the program.
      AGGREGATOR_NOTIFY_COMMAND = notifyCommand;

      # A unit starts with an empty environment, and an interpreter's compiled-in CA
      # paths may not exist on NixOS, which leaves zero trusted roots. Set on the
      # unit so the whole process tree gets it. SSL_CERT_FILE is read by OpenSSL
      # (python's ssl), NIX_SSL_CERT_FILE by nixpkgs' cacert wrappers (gh, git, curl).
      SSL_CERT_FILE = caBundle;
      NIX_SSL_CERT_FILE = caBundle;
    } // lib.optionalAttrs brokerOnHost {
      # gh-token.service has already waited for the network. A second wait could
      # end online with the expired token that mint failed to replace.
      AGGREGATOR_NETWORK_WAIT_SEC = "0";
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${ingestScript}/bin/aggregator-ingest";
      # oneshot has no start timeout by default, so a wedged run would hold the unit
      # activating and every later tick would no-op. 4h is above a cold first run of
      # the sessions source (about 3 h); on expiry the unit fails and is recorded.
      TimeoutStartSec = "4h";
      ExecStopPost = [
        (unitFailure.user {
          summary = "aggregator all-sources ingest failed. Likely: GitHub App host token missing or stale (systemctl --user start gh-token.service), no usable CA bundle, or a run that ended with errors (exit 3).";
          quietOffline = true;
        })
      ];
      # Kept quiet so the fans stay down; the longer wall time costs nothing.
      #   CPUQuota      half a core on average.
      #   CPUAffinity   one CPU: CPUQuota caps the average, not the burst, so a
      #                 multi-threaded phase still heats every core. CPU 0 exists on
      #                 every host and VM.
      #   Nice, CPUSchedulingPolicy, IOSchedulingClass: anything interactive
      #                 pre-empts it.
      CPUQuota = "50%";
      CPUAffinity = "0";
      Nice = 19;
      CPUSchedulingPolicy = "idle";
      IOSchedulingClass = "idle";
      StandardOutput = "journal";
      StandardError = "journal";
    };
  };

  systemd.user.timers.aggregator-ingest = {
    description = "Aggregator: all-sources ingest timer (every 30 min)";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # sessions feeds memory recall and changes by the minute; a tick with nothing
      # new costs the local sources a directory walk. A run still active skips the tick.
      OnCalendar = "*:0/30";
      # Catch up after boot once the network is back, jittered off the tick boundary
      # other user timers share.
      OnBootSec = "5min";
      RandomizedDelaySec = "3min";
      Persistent = true;
    };
  };
}
