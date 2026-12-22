# Shared builders for the per-feature VM checks:
#   mkTest         full primary-host import (HM, autoLogin, everything), for
#                  lanes that exercise the integrated graphical stack.
#   mkMinimalTest  base profile + extraModules; no HM, no autoLogin.
#   mkFeatureTest  base profile + extraModules + a per-test HM entrypoint
#                  (`hm` → home/_test-<lane>.nix), so the hash ignores HM
#                  modules that entrypoint does not import.
#
# Every node is named `workstation`; the host mkTest models is flake.nix's
# `primaryHost`.
{ pkgs, inputs }:

let
  lib = pkgs.lib;

  # Full-host node: flake.nix `primaryHost` under the test framework's
  # read-only nixpkgs. ./workstation-vm.nix says what is stripped.
  node = { config, ... }: {
    imports = [ (import ./workstation-vm.nix { inherit (inputs) workstation; }) ];

    users.users.jonathan = {
      linger = true;
      initialPassword = lib.mkForce "test";
    };

    # Scaled down from production's GC thresholds, which exceed this VM's disk
    # and would auto-GC on every build.
    nix.settings = {
      min-free = 128 * 1024 * 1024;
      max-free = 1024 * 1024 * 1024;
    };

    # Auto-login into a real X session so kitty has a DISPLAY and can be driven
    # by remote control.
    services.displayManager.autoLogin = {
      enable = true;
      user = "jonathan";
    };

    # Fits GitHub Actions ubuntu-latest (16 GiB / 4 cores) and keeps jonathan's
    # HM activation inside its start timeout; a smaller disk filled up.
    virtualisation = {
      memorySize = 6144;
      cores = 4;
      diskSize = 12288;
    };

    # Do not boot the production microvms nested: with no egress,
    # research-agent-egress-init retries DNS forever and blocks
    # multi-user.target, and a missing share makes virtiofsd exit and the
    # microvm restart-loop. The share paths are still stubbed for tests/base.nix.
    # All three levels are listed: tmpfiles creates missing parents as root,
    # then refuses the jonathan -> root -> jonathan hop as an unsafe transition.
    systemd.tmpfiles.rules = [
      "d /home/jonathan/Repos 0755 jonathan users -"
      "d /home/jonathan/Repos/research-agent 0755 jonathan users -"
      "d /home/jonathan/Repos/research-agent/reports 0755 jonathan users -"
    ];
    systemd.services."install-microvm-research-agent".wantedBy =
      lib.mkForce [ ];
    systemd.services."microvm@research-agent".wantedBy = lib.mkForce [ ];
    systemd.services."microvm-virtiofsd@research-agent".wantedBy =
      lib.mkForce [ ];
    systemd.services."install-microvm-scraper".wantedBy = lib.mkForce [ ];
    systemd.services."microvm@scraper".wantedBy = lib.mkForce [ ];
    systemd.services."microvm-virtiofsd@scraper".wantedBy = lib.mkForce [ ];
  };

  # Minimal node — base profile + agenix scaffolding only. Lanes opt in
  # to feature profiles via `extraModules`.
  mkMinimalNode = extraModules: { config, ... }: {
    imports = [
      inputs.agenix.nixosModules.default
      ../../profiles/base.nix
    ] ++ extraModules;

    boot.loader.systemd-boot.enable = lib.mkForce false;
    boot.loader.efi.canTouchEfiVariables = lib.mkForce false;

    users.users.jonathan.initialPassword = lib.mkForce "test";

    virtualisation = {
      memorySize = 1024;
      cores = 2;
      diskSize = 2048;
    };
  };

  # Feature node: base + agenix + extraModules + a per-test HM entrypoint
  # (such as home/_test-claude-pane.nix) that imports only what the lane
  # exercises, so other HM modules do not change the vm-* hash.
  mkFeatureNode = { extraModules, hm }: { config, ... }: {
    imports = [
      inputs.agenix.nixosModules.default
      inputs.home-manager.nixosModules.home-manager
      ../../profiles/base.nix
    ] ++ extraModules;

    boot.loader.systemd-boot.enable = lib.mkForce false;
    boot.loader.efi.canTouchEfiVariables = lib.mkForce false;

    home-manager = {
      useGlobalPkgs = true;
      useUserPackages = true;
      users.jonathan = import hm;
    };

    users.users.jonathan = {
      linger = true;
      initialPassword = lib.mkForce "test";
    };

    virtualisation = {
      memorySize = 2048;
      cores = 2;
      diskSize = 4096;
    };
  };
in
{
  # mypy mis-parses some testScript heredocs, so type checking is off, the
  # same in every lane.
  mkTest = { name, testScript, extraModules ? [] }: pkgs.testers.runNixOSTest {
    inherit name testScript;
    skipTypeCheck = true;
    nodes.workstation = { imports = [ node ] ++ extraModules; };
  };

  mkMinimalTest = { name, testScript, extraModules ? [] }:
    pkgs.testers.runNixOSTest {
      inherit name testScript;
      skipTypeCheck = true;
      nodes.workstation = mkMinimalNode extraModules;
    };

  mkFeatureTest = { name, testScript, hm, extraModules ? [] }:
    pkgs.testers.runNixOSTest {
      inherit name testScript;
      skipTypeCheck = true;
      nodes.workstation = mkFeatureNode { inherit extraModules hm; };
    };
}
