# Scheduled Nix garbage collection, keeping recently built store paths alive
# across it. min-free/max-free (modules/common.nix) also collects during build
# spikes.
#
# `--delete-older-than` ages out profile generations only; every unrooted store
# path goes on the next run however fresh, including dev shells from
# `nix develop --command` and crane `cargoArtifacts`. Nix has no age gate for
# unrooted paths (NixOS/nix#7572), so the nix-gc unit roots every path
# registered in the last `days` days for the run only: preStart pins them in
# gcroots/keep-recent, postStop removes them on success and failure. The
# emergency collector and a manual `nix-collect-garbage` still see them as
# garbage. A pinning failure fails the unit before collection starts.
#
# Fail-closed pinning means a broken `nix path-info` stops all scheduled GC, so
# ExecStopPost writes the failure record (lib/unit-failure.nix).
#
# Age is registration time, not last use: an unchanged unrooted closure is still
# collected once every `days`+1 nights. Closures that must never go cold want a
# real root (`nix develop --profile`, nix-direnv).
{ config, lib, pkgs, ... }:
let
  cfg = config.services.nixGcKeepRecent;
  rootsDir = "/nix/var/nix/gcroots/keep-recent";

  unitFailure = import ../../lib/unit-failure.nix { inherit pkgs; };

  # Runs on success and failure alike.
  postStop = pkgs.writeShellScript "nix-gc-post-stop" (import ../../lib/script.nix ./nix-gc-post-stop.sh {
    coreutils = pkgs.coreutils;
    rootsDir = rootsDir;
  });

  pinRecent = pkgs.writeShellApplication {
    name = "nix-gc-pin-recent";
    runtimeInputs = [ config.nix.package pkgs.jq pkgs.coreutils pkgs.findutils ];
    text = import ../../lib/script.nix ./nix-gc-pin-recent.sh {
      days = toString cfg.days;
      rootsDir = rootsDir;
    };
  };
in
{
  imports = [ ./unit-failures.nix ];

  options.services.nixGcKeepRecent.days = lib.mkOption {
    type = lib.types.ints.positive;
    default = 7;
    description = ''
      Store paths registered within this many days survive the scheduled
      nix-gc run even when nothing roots them. Emergency (min-free) and
      manual collections are unaffected.
    '';
  };

  config = {
    nix.gc = {
      automatic = true;
      dates = [ "daily" ];
      options = "--delete-older-than 14d";
    };

    # Power loss mid-run skips postStop; drop leftover roots at boot so
    # they never outlive the run that made them by more than one boot.
    systemd.tmpfiles.rules = [ "R ${rootsDir}" ];

    systemd.services.nix-gc = {
      preStart = "${lib.getExe pinRecent}";
      postStop = "${postStop}";
      serviceConfig.ExecStopPost = [
        (unitFailure.system {
          summary = "Scheduled Nix garbage collection failed; no scheduled GC runs until this is fixed (the keep-recent pin step fails closed).";
        })
      ];
    };
  };
}
