# Meetily (local meeting transcription), running from login so meeting
# detection is always on. Package: overlays/meetily-actuallyfree.nix.
#
# The window opens at login; closing it hides Meetily to the tray, where it
# keeps watching for calls. "Quit" from the tray exits 0, so the unit stays
# stopped until the next login (Restart is on-failure only).
#
# The installed .desktop (Exec=meetily) puts Meetily in the menu; Meetily is
# single-instance, so launching it from there focuses the running copy.
{ config, lib, pkgs, ... }:
{
  # VM test guests swap in a stub (tests/lib/workstation-vm.nix): the real
  # package is a ~40 min source build that PR CI cannot fetch from the cache.
  options.meetily.package = lib.mkOption {
    type = lib.types.package;
    default = pkgs.meetily-actuallyfree;
    description = "The Meetily package to install and start at login.";
  };

  config.home.packages = [ config.meetily.package ];

  config.systemd.user.services.meetily = {
    Unit = {
      Description = "Meetily meeting transcription";
      After = [ "graphical-session.target" "pipewire.service" "wireplumber.service" ];
      PartOf = [ "graphical-session.target" ];
      # A deploy must not restart it mid-recording (home-manager restarts
      # changed units on switch); a new version takes over at the next login.
      X-SwitchMethod = "keep-old";
    };
    Service = {
      Type = "simple";
      ExecStart = "${config.meetily.package}/bin/meetily";
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };
}
