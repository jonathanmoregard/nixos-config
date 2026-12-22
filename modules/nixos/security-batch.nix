# services.securityBatch.<name>: scheduled, sandboxed security scans whose
# verdict reaches Claude sessions. One file per runner under security-batch/,
# optionally with <name>.accepted.txt beside it.
#
# Script contract: cwd = $RUN_DIR (fresh runs/<utc>-<rand>/); $PREVIOUS_DIR is
# the last run that exited 0, the baseline ("" on the first run, which seeds
# it); $ACCEPTED_FINDINGS lists IDs to subtract; $CACHE_DIRECTORY holds tool
# databases. Exit 0 = clean, 1 = new findings, 3 = a tool failed (run every step
# first); 75 is reserved for the module's offline skip. summary.txt (counts and
# IDs) is the only text that leaves the run dir: [A-Za-z0-9 =:;,.@_>-], 200
# chars.
#
# A failure lands in lib/unit-failure.nix's record, shown at every SessionStart,
# plus a desktop toast; only a run that exits 0 clears it. A failing run never
# becomes `previous`, so a finding fails every run until fixed or accepted.
#
# State lives in /var/lib/security-batch/<name>, 0750 secbatch-<name>:users so
# jonathan can read results; DynamicUser would put it under /var/lib/private
# (0700 root). System units, not user timers, so a scanner parsing untrusted
# feeds gets its own uid instead of jonathan's home and credentials.
{ config, lib, pkgs, ... }:
let
  inherit (lib) mkOption types;
  runners = config.services.securityBatch;

  stateRoot = "/var/lib/security-batch";
  userOf = name: "secbatch-${name}";
  unitFailure = import ../../lib/unit-failure.nix { inherit pkgs; };

  # Exit code reserved for "offline, nothing ran"; listed in SuccessExitStatus
  # so it is not a failure, and distinguished from 0 so it clears nothing.
  skipCode = 75;

  networkOnline = import ../../home/network-online-script.nix { inherit pkgs; };

  # ExecStart: gate, run dir, the runner, then rotate links and prune.
  wrapper = name: r: pkgs.writeShellApplication {
    name = "security-batch-${name}-run";
    runtimeInputs = [ pkgs.coreutils pkgs.findutils networkOnline ];
    text = ''
      state=${stateRoot}/${name}
      if ! network-online; then
        echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) offline" > "$state/last-skip"
        echo "security-batch ${name}: SKIP offline; previous verdict and failure record left as they were"
        exit ${toString skipCode}
      fi

      mkdir -p "$state/runs"
      run=$(mktemp -d "$state/runs/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")
      chmod 0750 "$run"
      prev=""
      [ -d "$state/previous" ] && prev=$(readlink -f "$state/previous")
      echo "security-batch ${name}: run $run, previous ''${prev:-<none: seeding>}"

      rc=0
      ( cd "$run" && RUN_DIR="$run" PREVIOUS_DIR="$prev" \
          ACCEPTED_FINDINGS=${r.acceptedFindings} exec ${lib.getExe r.script} ) || rc=$?
      [ "$rc" -ne ${toString skipCode} ] || rc=3   # 75 is the module's, not the runner's
      echo "$rc" > "$run/exit-status"

      # Cap what a run keeps on disk.
      find "$run" -type f -size +64M -print -exec truncate -s 64M {} + \
        | sed 's/^/security-batch ${name}: truncated to 64 MiB: /'

      link() { ln -sfn "runs/$(basename "$run")" "$state/.$1" && mv -T "$state/.$1" "$state/$1"; }
      link latest
      [ "$rc" -ne 0 ] || link previous

      # Retention: 90 days, never the dirs the links point at.
      keep_latest=$(readlink -f "$state/latest")
      keep_prev=$(readlink -f "$state/previous" || true)
      find "$state/runs" -mindepth 1 -maxdepth 1 -type d -mtime +90 -print0 \
        | while IFS= read -r -d "" d; do
            [ "$d" = "$keep_latest" ] || [ "$d" = "$keep_prev" ] || rm -r -- "$d"
          done

      echo "security-batch ${name}: exit $rc"
      exit "$rc"
    '';
  };

  summary = pkgs.writeShellApplication {
    name = "security-batch-summary";
    runtimeInputs = [ pkgs.coreutils pkgs.util-linux ];
    text = import ../../lib/script.nix ./security-batch-summary.sh { inherit stateRoot; };
  };

  runnerOpts = { name, ... }: {
    options = {
      schedule = mkOption {
        type = types.str;
        example = "Sun 03:00";
        description = "systemd OnCalendar expression.";
      };
      timeout = mkOption {
        type = types.str;
        example = "2h";
        description = "TimeoutStartSec. Required: a oneshot's default is infinity.";
      };
      script = mkOption {
        type = types.package;
        description = "Runner executable (lib.getExe), e.g. writeShellApplication.";
      };
      acceptHint = mkOption {
        type = types.str;
        default = "accept in security-batch/${name}.accepted.txt";
        description = "How a finding is accepted; ends the failure record's summary.";
      };
      acceptedFindings = mkOption {
        type = types.path;
        default = pkgs.writeText "security-batch-${name}-accepted.txt" "";
        description = "Passed as $ACCEPTED_FINDINGS; the runner subtracts it.";
      };
      credentials = mkOption {
        type = types.attrsOf types.str;
        default = { };
        description = "LoadCredential= name → host path; read $CREDENTIALS_DIRECTORY/<name>.";
      };
      serviceConfig = mkOption {
        type = types.attrsOf types.anything;
        default = { };
        description = "Merged over the module's serviceConfig (relax with a comment).";
      };
    };
  };
in
{
  options.services.securityBatch = mkOption {
    type = types.attrsOf (types.submodule runnerOpts);
    default = { };
    description = "Scheduled security batch runners; see the header of this file.";
  };

  imports = [ ./unit-failures.nix ];

  config = lib.mkIf (runners != { }) {
    assertions = lib.mapAttrsToList (name: _: {
      assertion = builtins.match "[a-z][a-z0-9-]{0,22}" name != null;
      message = "services.securityBatch.${name}: name must match [a-z][a-z0-9-]{0,22} (system user secbatch-<name> ≤ 32 chars).";
    }) runners;

    users.users = lib.mapAttrs' (name: _: lib.nameValuePair (userOf name) {
      isSystemUser = true;
      group = "users";
      description = "security-batch runner ${name}";
    }) runners;

    systemd.services = lib.mapAttrs' (name: r: lib.nameValuePair "security-batch-${name}" {
      description = "Security batch runner ${name}";
      unitConfig.ConditionACPower = true;
      # A deploy must not kill a sweep halfway.
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe (wrapper name r);
        # A skip (75) is a success that clears nothing.
        ExecStopPost = [
          (unitFailure.system {
            summaryCommand = [ (lib.getExe summary) name r.acceptHint ];
            inspect = "ls ${stateRoot}/${name}/latest/; journalctl -u security-batch-${name}.service -n 200";
          })
        ];
        SuccessExitStatus = [ skipCode ];
        TimeoutStartSec = r.timeout;
        User = userOf name;
        Group = "users";
        UMask = "0027";
        StateDirectory = "security-batch/${name}";
        StateDirectoryMode = "0750";
        CacheDirectory = "security-batch/${name}";
        CacheDirectoryMode = "0700";
        LoadCredential = lib.mapAttrsToList (k: v: "${k}:${v}") r.credentials;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        CapabilityBoundingSet = "";
        MemoryMax = "4G";
        TasksMax = 512;
        Nice = 19;
        IOSchedulingClass = "idle";
        CPUSchedulingPolicy = "idle";
      } // r.serviceConfig;
    }) runners;

    systemd.timers = lib.mapAttrs' (name: r: lib.nameValuePair "security-batch-${name}" {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = r.schedule;
        Persistent = true;
        RandomizedDelaySec = "1h";
      };
    }) runners;
  };
}
