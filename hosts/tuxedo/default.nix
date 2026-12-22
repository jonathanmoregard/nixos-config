# TUXEDO InfinityBook Pro AMD Gen10 (Ryzen AI 9 HX 370) — Dellan's
# successor. Everything hardware-neutral lives in profiles/workstation/;
# this file keeps only what is tied to this laptop's hardware and identity.
# Disk layout mirrors dellan: LUKS2 `cryptroot` + btrfs @ @home @nix @log.
{ pkgs, ... }:
{
  imports = [
    ./hardware-configuration.nix
    ./swap.nix
    ../../profiles/workstation
    ../../modules/nixos/tuxedo-infinitybook-pro-15-gen10-amd.nix
    # Tuxedo only: the model needs ~45 GiB of RAM, which dellan lacks.
    ../../modules/nixos/offline-ai.nix
    ../../modules/nixos/offline-tools.nix
    # Tuxedo only: speech-to-text on the Radeon 890M for Meetily.
    ../../modules/nixos/local-stt.nix
    # Tuxedo only: quiet background AI (freeze when hot/battery/dictating) + telemetry.
    ../../modules/nixos/ai-throttle.nix

    # Projects claude-config's runtime subset into ~/.claude. tuxedo only:
    # it is the host where ~/.claude is a live agent config.
    ../../modules/nixos/claude-runtime-mounts.nix
    # Keeps the tree those mounts are served FROM up to date, as a system user
    # jonathan cannot write. Pairs with the module above and must be imported
    # with it: the mounts name that clone as their source.
    ../../modules/nixos/claude-runtime-deploy.nix
    ../../modules/nixos/claude-mcp-import.nix
    ../../modules/nixos/claude-mcp-servers.nix
  ];

  networking.hostName = "tuxedo";

  # Let TRIM through LUKS: dm-crypt otherwise drops every discard, and this
  # DRAM-less SSD, seeing nearly all of itself as live, stalls in garbage
  # collection under write bursts. Cost: the free-block layout is visible on the
  # raw disk. bypassWorkqueues does the crypto inline instead of through kcryptd.
  # Both take effect on the next boot.
  boot.initrd.luks.devices."cryptroot" = {
    allowDiscards = true;
    bypassWorkqueues = true;
  };

  # Flash the Corne (QMK) without sudo: the rules tag bootloader devices
  # `uaccess`, so the seat's user gets an ACL. The toolchain is declared here
  # because upstream qmk_firmware has no shell.nix; the flashing-corne skill
  # calls qmk and avrdude from PATH, and nixpkgs' qmk does not provide avrdude.
  hardware.keyboard.qmk.enable = true;
  environment.systemPackages = [
    pkgs.qmk
    pkgs.avrdude
  ];
  # secrets/github-app-key.age is encrypted to this host's key only.
  services.githubAppBroker.enable = true;
  # claude-code-dev-box (public: `gh api /apps/claude-code-dev-box`).
  services.githubAppBroker.appId = 3433130;

  # Pinned to the uids the install assigned rather than rewritten on a running
  # system; nothing depends on the number.
  users.users.jonathan.uid = 1003;
  services.claudeAgentUsers.uidBase = 999;

  # Dellan's user key, so the outgoing laptop can configure this one during
  # the overlap. Remove when Dellan is retired.
  users.users.jonathan.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINT9HeHhu82OoNsAHe/QAh116pSEANuZUr1h5m8R8kpp jonathan@dellan"
  ];

  # The ~197 DPI panel: Muffin does only integer scale on X11 and picks 2x, so
  # this uses its X11 fractional scaling at 150% (rendered at 2x, scaled down
  # through RandR). The scale must be one Muffin offers for this mode:
  # 1.502347469329834 is its 150% step for 2560x1600. A layout saved from
  # Display settings overrides this, and external-monitor layouts are not covered.
  environment.etc."xdg/monitors.xml".text = ''
    <monitors version="2">
      <configuration>
        <logicalmonitor>
          <x>0</x>
          <y>0</y>
          <scale>1.502347469329834</scale>
          <primary>yes</primary>
          <monitor>
            <monitorspec>
              <connector>eDP-1</connector>
              <vendor>BOE</vendor>
              <product>NE153QDM-NZ2</product>
              <serial>0x00000000</serial>
            </monitorspec>
            <mode>
              <width>2560</width>
              <height>1600</height>
              <rate>300</rate>
            </mode>
          </monitor>
        </logicalmonitor>
      </configuration>
    </monitors>
  '';
  # Fractional scales only validate with this feature on; without it Muffin
  # rejects the entry above and falls back to 2x.
  home-manager.users.jonathan.dconf.settings."org/cinnamon/muffin".experimental-features =
    [ "x11-randr-fractional-scaling" ];
  # Muffin doubles the dconf cursor-size (24) for its own pointer, but
  # libXcursor apps (kitty, Chrome) take Xcursor.size as-is; match the 2x.
  home-manager.users.jonathan.home.pointerCursor.size = 48;

  # agenix-rekey per-host config, as in hosts/dellan/default.nix. Only the
  # public half of the host key is here.
  age.rekey.hostPubkey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO87IyCf5NBoDUYvRmjqmqa4bB02YItZu3RgeJ/JHgyu root@tuxedo";
  age.rekey.localStorageDir = ../../secrets/rekeyed/tuxedo;
}
