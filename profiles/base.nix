{ lib, pkgs, ... }:
{
  # tests/lib/common.nix mkForce-disables this so the test VM boots without
  # touching EFI variables.
  boot.loader.systemd-boot.enable = true;
  # Trims the boot menu and /boot entries; older generations stay GC-able.
  boot.loader.systemd-boot.configurationLimit = 8;
  boot.loader.efi.canTouchEfiVariables = true;

  # hostName is per-machine: hosts/<name>/.
  networking = {
    networkmanager.enable = true;
  };

  time.timeZone = "Europe/Stockholm";
  i18n.defaultLocale = "en_US.UTF-8";

  # Swedish keyboard layout (system console; Cinnamon DE handles X/Wayland separately)
  console.keyMap = "sv-latin1";
  services.xserver.xkb = {
    layout = "se";
    variant = "";
  };

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      # Keyboard-interactive is the other password path (PAM prompts);
      # keys only.
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
    };
  };

  # No `initialPassword`: jonathan's sudo password is the one gate between an
  # agent running as jonathan and root, and so the host-key-only secrets. With
  # mutableUsers it would only apply at account creation anyway. Throwaway hosts
  # (hosts/vm, tests/lib/common.nix, feature-vm.nix) set their own. Enforced by
  # checks.x86_64-linux.dellan-initial-password-null.
  users.users.jonathan = {
    isNormalUser = true;
    # Pinned so a fresh install is reproducible; otherwise the first-created
    # normal user takes 1000. A host whose live uid differs overrides this
    # (NixOS never rewrites an existing uid). Never hardcode the number: read
    # config.users.users.jonathan.uid, `id -u`, or %t.
    uid = lib.mkDefault 1000;
    extraGroups = [ "wheel" "networkmanager" "video" ];
    shell = pkgs.zsh;
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPf3ZLrzmf0pNSTJS603CaNb6in/ctXc0hZSJ9BflOVl jonathan@nixos-vm"
    ];
  };

  # wheel must type a password for sudo: host-key-only agenix secrets (the
  # GitHub App key) are readable only by a system user so that jonathan, the
  # principal agents run as, cannot read them, and passwordless sudo would undo
  # that. Asserted by vm-base (`sudo -n true` as jonathan must fail). The one
  # narrow exception is the deploy webhook's NOPASSWD rule in
  # nixos-auto-deploy.nix.
  security.sudo.wheelNeedsPassword = true;

  # ...and never caches it: with a timestamp, a process sharing jonathan's
  # terminal (an agent's shell) gets sudo for free. Every sudo prompts; use
  # `sudo -i` to run several. Asserted by vm-base.
  security.sudo.extraConfig = lib.mkBefore ''
    Defaults timestamp_timeout=0
  '';

  # Enable zsh system-wide (required for it to be a valid login shell)
  programs.zsh.enable = true;

  services.btrfs.autoScrub = {
    enable = true;
    interval = "weekly";
    fileSystems = [ "/" ];
  };

  # /tmp ages on write time: systemd's tmp.conf uses `abcmABM` and removes an
  # entry only once every timestamp is past the cutoff, but readers plus
  # relatime keep atimes fresh, so nothing aged out. `bcmBM` drops atime. This
  # lands in 00-nixos.conf, which sorts before tmp.conf and so wins. Asserted by
  # vm-base.
  systemd.tmpfiles.rules = [
    "q /tmp 1777 root root bcmBM:10d"
  ];

  system.stateVersion = "25.11";
}
