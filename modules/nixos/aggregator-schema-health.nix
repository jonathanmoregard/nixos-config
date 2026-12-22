# Aggregator schema-skew detector. The reader (aggregator-mcp) refuses every
# call when the cache's `PRAGMA user_version` differs from its SCHEMA_VERSION,
# while the writer (the ingest run) stamps its own version and exits 0, so a
# reader and writer at different versions kill recall with no unit failing.
# This hourly check compares the reader's, the writer's and the cache's version.
#
# It cannot live inside the ingest run (a stale writer cannot see its own
# staleness) and must not run `aggregator`: every subcommand but `embed` runs
# migrate(), which re-stamps the cache. The probe opens the cache read-only and
# reads each subject's SCHEMA_VERSION as text, never its own, so a probe from
# the writer's package still detects skew. AGGREGATOR_SCHEMA_PROBE overrides it
# with an executable; tests/base.nix drives the script through stubs.
#
# The probe's exit code is the unit's: 0 fine, 10 writer behind, 20 recall dead,
# 30 could not measure; 1 and 2 mean the detector itself broke. Only a verified
# healthy run exits 0. The failed state stays; the toast is debounced 24h on its
# own stamp, which a healthy run clears so a re-break toasts again.
#
# Nothing here may spell a path under the home directory: tests/base.nix greps
# the generated script text for it.
{ config, pkgs, lib, ... }:
let
  # Absolute: a bare `notify-send` would depend on the user manager's PATH.
  notifyCommand = "${pkgs.libnotify}/bin/notify-send";

  # Stdlib-only, so the wrapper's venv costs nothing at runtime.
  probeBin = "${pkgs.aggregator}/bin/aggregator-schema-probe";

  # The derivation aggregator-ingest.service execs, so the probe measures the
  # writer that stamps the cache; a profile path or PATH search may not.
  writerBin = lib.getExe pkgs.aggregator;

  healthScript = pkgs.writeShellApplication {
    name = "aggregator-schema-health";
    # findutils for the debounce's `find`, which coreutils lacks.
    runtimeInputs = [ pkgs.coreutils pkgs.findutils pkgs.libnotify ];
    text = import ../../lib/script.nix ./aggregator-schema-health.sh {
      probeBin = probeBin;
      notifyCommand = notifyCommand;
    };
  };

  unitFailure = import ../../lib/unit-failure.nix { inherit pkgs; };

  # Backstop for the detector itself dying: killed, timed out, unable to start.
  # Reached only through OnFailure, which also fires after an unhealthy verdict
  # the script already announced; telling the two apart is its main job.
  healthFailureNotifyScript =
    pkgs.writeShellScript "aggregator-schema-health-failure-notify" (import ../../lib/script.nix ./aggregator-schema-health-failure-notify.sh {
      coreutils = pkgs.coreutils;
      findutils = pkgs.findutils;
      notifyCommand = notifyCommand;
    });
in
{
  systemd.user.services.aggregator-schema-health = {
    description = "Aggregator: cache/reader/writer schema-skew check";
    unitConfig.OnFailure = "aggregator-schema-health-failure-notify.service";
    environment = {
      # No `aggregator` is on a user unit's PATH, so the writer is named. Set on the
      # unit so `systemctl --user show -p Environment` and tests/base.nix read it.
      AGGREGATOR_WRITER_BIN = writerBin;
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${healthScript}/bin/aggregator-schema-health";
      # oneshot has no start timeout by default, so a wedged check would hold the
      # unit activating and every later tick would no-op. A runaway bound only.
      TimeoutStartSec = "2min";
      # The shared record reaches Claude sessions; the toast stays with the
      # verdict-aware, debounced OnFailure notifier below.
      ExecStopPost = [
        (unitFailure.user {
          summary = "aggregator recall detector failed or found recall unhealthy; its verdict is in the unit journal.";
          toast = false;
        })
      ];
      StandardOutput = "journal";
      StandardError = "journal";
    };
  };

  # Reached only through OnFailure, so no wantedBy.
  systemd.user.services.aggregator-schema-health-failure-notify = {
    description = "Desktop notification: aggregator recall detector failed";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${healthFailureNotifyScript}";
    };
  };

  systemd.user.timers.aggregator-schema-health = {
    description = "Aggregator: schema-skew check timer (hourly)";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Skew changes only on a deploy or pull; hourly bounds how long a broken index
      # goes unnoticed.
      OnCalendar = "hourly";
      Persistent = true;
      # Soon after boot: a deploy is when the writer's pin changes.
      OnBootSec = "10min";
      RandomizedDelaySec = "5min";
    };
  };
}
