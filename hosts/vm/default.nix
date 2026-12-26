{ config, pkgs, ... }:
{
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos/desktop.nix
    ../../modules/nixos/docker.nix  # TODO(nixos-migration): swap for microvm.nix (Firecracker)
    ../../modules/nixos/tailscale.nix
    ../../modules/nixos/agenix-rekey-common.nix
  ];

  # No rekeyed secrets use this host's key, but the agenix-rekey assertion needs
  # a pubkey to evaluate.
  age.rekey.hostPubkey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJaYUR/n99axrFFFr/uv987jwaa6fYik7Ykf9iRSieZV root@nixos-vm";
  age.rekey.localStorageDir = ../../secrets/rekeyed/nixos-vm;

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  networking = {
    hostName = "nixos-vm";
    networkmanager.enable = true;
  };

  time.timeZone = "Europe/Stockholm";
  i18n.defaultLocale = "en_US.UTF-8";

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      PermitRootLogin = "no";
    };
  };

  users.users.jonathan = {
    isNormalUser = true;
    initialPassword = "changeme"; # pragma: allowlist secret
    extraGroups = [ "wheel" "networkmanager" ];
    shell = pkgs.zsh;
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPf3ZLrzmf0pNSTJS603CaNb6in/ctXc0hZSJ9BflOVl jonathan@nixos-vm"
    ];
  };

  security.sudo.wheelNeedsPassword = false;

  # Required for zsh to be a valid login shell.
  programs.zsh.enable = true;

  system.stateVersion = "25.11";
}
