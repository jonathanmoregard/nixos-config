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
    # Tuxedo only: speech-to-text on the Radeon 890M for Voquill.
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
    # Merges that clone's settings.json into the live ~/.claude/settings.json,
    # the one entry the mounts cannot serve as a link.
    ../../modules/nixos/claude-settings-sync.nix
    ../../modules/nixos/claude-mcp-import.nix
    ../../modules/nixos/claude-mcp-servers.nix
  ];

  networking.hostName = "tuxedo";

  # Let TRIM through LUKS. Without it dm-crypt drops every discard
  # (discard_max_bytes=0 on cryptroot), so weekly fstrim only ever reached
  # /boot and btrfs could not enable discard=async: the DRAM-less SN7100
  # saw nearly all 4 TB as live and stalled in garbage collection under
  # write bursts (100% busy at single-digit MB/s, ~1 GB writeback stuck
  # for ~18 s, 2026-11-11). Cost: free-block layout is visible on the raw
  # disk; contents are not.
  # bypassWorkqueues: standard dm-crypt tuning for fast NVMe — do the
  # crypto inline instead of queueing every bio through kcryptd /
  # dmcrypt_write, which showed up in D state during those stalls.
  # Applied when initrd opens the device, i.e. on the next boot.
  boot.initrd.luks.devices."cryptroot" = {
    allowDiscards = true;
    bypassWorkqueues = true;
  };

  # Flash the Corne (QMK, ATmega32U4) without sudo. The rules tag the
  # bootloader devices `uaccess`, so the seat's logged-in user gets an ACL;
  # no group membership is involved. The toolchain is declared here because
  # upstream qmk_firmware dropped its shell.nix; the flashing-corne skill
  # calls qmk (compile) and avrdude (caterina flash) from PATH. nixpkgs' qmk
  # does not put avrdude on PATH, hence both.
  hardware.keyboard.qmk.enable = true;
  environment.systemPackages = [
    pkgs.qmk
    pkgs.avrdude
  ];
  # secrets/github-app-key.age is encrypted to this host's key only.
  services.githubAppBroker.enable = true;
  # The CodeRabbit key is encrypted to this host's key only, like the App
  # key above (secrets/secrets.nix).
  services.coderabbitBroker.enable = true;
  # claude-code-dev-box (public: `gh api /apps/claude-code-dev-box`).
  services.githubAppBroker.appId = 3433130;

  # The install created the agents before uids were pinned, so they took
  # 1000-1002 and jonathan 1003. Pin those live values rather than rewrite
  # uids on a running system; nothing depends on the number.
  users.users.jonathan.uid = 1003;
  services.claudeAgentUsers.uidBase = 999;

  # Dellan's user key, so the outgoing laptop can configure this one during
  # the overlap. Remove when Dellan is retired.
  users.users.jonathan.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINT9HeHhu82OoNsAHe/QAh116pSEANuZUr1h5m8R8kpp jonathan@dellan"
  ];

  # The 15.3" 2560x1600 panel is ~197 DPI. Muffin only does integer scale on
  # X11 and auto-picks 2x for it (a 1280x800 desktop), where Dellan's
  # ~162 DPI panel gets 1x. 1x with larger text was tried first and left the
  # panel, menu and Qt apps too small, so use Muffin's X11 fractional
  # scaling at 150% instead: toolkits render at 2x and the output is scaled
  # down through RandR. The scale must be one Muffin offers for this mode;
  # 1.502347469329834 is its 150% step for 2560x1600. Muffin reads
  # monitors.xml from XDG_CONFIG_DIRS as the system default; a layout saved
  # from Display settings (~/.config/cinnamon-monitors.xml) still overrides
  # it, and layouts with an external monitor attached are not covered by
  # this entry.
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

  # agenix-rekey per-host config — see hosts/dellan/default.nix. The host
  # key was generated on the machine during install; only its public half
  # is here.
  age.rekey.hostPubkey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO87IyCf5NBoDUYvRmjqmqa4bB02YItZu3RgeJ/JHgyu root@tuxedo";
  age.rekey.localStorageDir = ../../secrets/rekeyed/tuxedo;
}
