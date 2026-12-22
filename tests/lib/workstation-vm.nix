# The daily-driver workstation as a QEMU test guest: the modules flake.nix's
# mkWorkstation builds the real host from, minus what a VM cannot model. The
# host is flake.nix's `primaryHost`, passed in as `workstation.host` with
# `workstation.modules`.
{ workstation }:
{ lib, pkgs, ... }:
let
  hostDir = ../../hosts + "/${workstation.host}";
  githubAppKeyFixture = import ./github-app-key-fixture.nix { inherit pkgs; };
in
{
  imports = workstation.modules ++ [ (hostDir + "/default.nix") ];

  # A fixture GitHub App key this VM can open: the real ciphertext is
  # encrypted to the laptop's host key.
  age.identityPaths = [ "${githubAppKeyFixture}/id_ed25519" ];
  services.githubAppBroker.keyCiphertext =
    lib.mkForce "${githubAppKeyFixture}/github-app-key.age";
  # The App id tests/base.nix writes into jonathan's client config.
  services.githubAppBroker.appId = lib.mkForce 123;

  # Drop the laptop's hardware/disk config: the virtualisation module provides
  # a virtio rootfs, and the test boots without a bootloader.
  disabledModules = [ (hostDir + "/hardware-configuration.nix") ];
  boot.loader.systemd-boot.enable = lib.mkForce false;
  boot.loader.efi.canTouchEfiVariables = lib.mkForce false;

  # Hardware-only options a QEMU guest cannot model, forced off whatever host
  # is primary; a new host's platform driver goes here too.
  # tuxedo-drivers probes the laptop's embedded controller. Its kernel build
  # stays gated by tests/tuxedo-profile.nix.
  hardware.tuxedo-drivers.enable = lib.mkForce false;

  # The test framework disables the manual, so system.build.manual does not
  # exist, yet modules/nixos/offline-ai.nix interpolates its optionsJSON and
  # manualHTML. An empty stand-in lets the node evaluate; the `offline-ai`
  # check exercises the real wrapper.
  system.build.manual =
    let
      stub = pkgs.runCommand "nixos-manual-test-stub" { } ''
        mkdir -p "$out/share/doc/nixos"
        printf '{}\n' > "$out/share/doc/nixos/options.json"
      '';
    in
    {
      optionsJSON = stub;
      manualHTML = stub;
    };
}
