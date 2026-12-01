# Serialize memory-heavy Nix/feature-VM work across interactive sessions and
# root's auto-deploy while keeping lightweight Nix commands concurrent.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.buildCoordination;
  coordinationDir = "/home/jonathan/.nix-memory-pressure";
  lockPath = "${coordinationDir}/lock";

  memoryRunner = pkgs.writeShellApplication {
    name = "nix-memory-run";
    runtimeInputs = with pkgs; [ coreutils util-linux ];
    text = import ../../lib/script.nix ./nix-memory-run.sh {
      coordinationDir = lib.escapeShellArg coordinationDir;
      lockPath = lib.escapeShellArg lockPath;
    };
  };

  coordinatedNix = pkgs.writeShellApplication {
    name = "nix";
    runtimeInputs = with pkgs; [ coreutils systemd ];
    text = import ../../lib/script.nix ./nix.sh {
      package_nix = lib.escapeShellArg "${config.nix.package}/bin/nix";
      memoryRunner = memoryRunner;
    };
  };
in
{
  options.services.buildCoordination = {
    enable = lib.mkEnableOption "memory coordination for Nix and feature-VM jobs";

    maxJobs = lib.mkOption {
      type = lib.types.ints.positive;
      # 24-thread / 64 GiB host. Parallel builders share nix-daemon's
      # MemoryHigh (memory-pressure.nix), which throttles before OOMD kills.
      default = 4;
      description = "nix.settings.max-jobs: derivations built in parallel.";
    };

    cores = lib.mkOption {
      type = lib.types.ints.positive;
      default = 6;
      description = "nix.settings.cores: build threads per derivation.";
    };

    runnerPackage = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      internal = true;
      description = "Shared memory-admission helper package.";
    };

    nixPackage = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      internal = true;
      description = "Nix wrapper that coordinates memory-heavy subcommands.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.buildCoordination = {
      runnerPackage = memoryRunner;
      nixPackage = coordinatedNix;
    };

    # Stable across deployment generations. Jonathan can create this exact
    # path before first activation; tmpfiles fixes ownership/mode before any
    # root deploy timer runs. Root can open Jonathan's file without widening
    # access to other local users.
    systemd.tmpfiles.rules = [
      "d ${coordinationDir} 0700 jonathan users -"
      "f ${lockPath} 0600 jonathan users -"
    ];

    environment.systemPackages = [
      memoryRunner
      (lib.hiPrio coordinatedNix)
    ];

    nix.settings = {
      experimental-features = [ "cgroups" ];
      max-jobs = cfg.maxJobs;
      cores = cfg.cores;
      use-cgroups = true;
    };

    # Builds yield to interactive work: SCHED_BATCH keeps a build's threads
    # from preempting a dictation's (local-stt.nix) or the desktop's, and the
    # idle IO class gives them the disk only when nobody else wants it. A
    # build with the machine to itself runs as before.
    nix.daemonCPUSchedPolicy = "batch";
    nix.daemonIOSchedClass = "idle";
  };
}
