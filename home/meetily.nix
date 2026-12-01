# Meetily (local meeting transcription), running from login so meeting
# detection is always on. Package: overlays/meetily-actuallyfree.nix.
#
# The window opens at login; closing it hides Meetily to the tray, where it
# keeps watching for calls. "Quit" from the tray exits 0, so the unit stays
# stopped until the next login (Restart is on-failure only).
#
# The installed .desktop (Exec=meetily) puts Meetily in the menu; Meetily is
# single-instance, so launching it from there focuses the running copy.
{ pkgs, ... }:
{
  home.packages = [ pkgs.meetily-actuallyfree ];

  systemd.user.services.meetily = {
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
      ExecStart = "${pkgs.meetily-actuallyfree}/bin/meetily";
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };
}
