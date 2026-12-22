{ pkgs, ... }:
{
  # Firmware updates (LVFS) — `fwupdmgr refresh && fwupdmgr update`
  services.fwupd.enable = true;

  services.libinput = {
    enable = true;
    touchpad = {
      tapping = true;
      naturalScrolling = true;
      disableWhileTyping = true;
    };
  };

  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
  };

  # nix-ld runs pre-built dynamically linked binaries, such as the Claude Code
  # native installer's, that expect /lib64/ld-linux-x86-64.so.2.
  programs.nix-ld.enable = true;

  # appimage-run behind binfmt, so an AppImage runs when executed. Wispr Flow
  # updates itself as an AppImage in $HOME and refuses to start without this
  # handler. Beeper's AppImage lacks the magic bytes the handler matches, so it
  # uses its own launcher (home/beeper.nix).
  programs.appimage = {
    enable = true;
    binfmt = true;
  };

  # tiny_power_button sends PID 1 a raw SIGRTMIN+4 (poweroff) on every ACPI
  # power-button notify, bypassing logind, and this InfinityBook's firmware fires
  # one at s2idle entry and on lid open, so suspend ended in poweroff. The
  # regular `button` driver still lets logind handle the key per HandlePowerKey.
  boot.blacklistedKernelModules = [ "tiny_power_button" ];

  # Lid close behavior — suspend on battery, ignore on AC (laptop docked)
  services.logind.settings.Login = {
    HandleLidSwitch = "suspend";
    HandleLidSwitchExternalPower = "ignore";
    HandleLidSwitchDocked = "ignore";
  };

  # Audio — PipeWire (Cinnamon does not pull this in by default)
  services.pulseaudio.enable = false;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };
  security.rtkit.enable = true;

  # Printing + mDNS network printer discovery
  services.printing.enable = true;
  services.avahi = {
    enable = true;
    nssmdns4 = true;
    openFirewall = true;
  };

  fonts.packages = with pkgs; [
    noto-fonts
    noto-fonts-color-emoji
    noto-fonts-cjk-sans
    liberation_ttf
    dejavu_fonts
  ];
}
