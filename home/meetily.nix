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

  # Video next to the audio: OBS records into the meeting folder's video/
  # while Meetily records (launched minimised if it isn't running). Meetily's
  # lifecycle hooks read hooks.json from its data folder, next to
  # meeting_detection.json, on every event. Start may wait up to 30 s for a
  # launched OBS; see overlays/meetily-actuallyfree/obs-hook.sh. The file is
  # pkgs.meetily-obs-hooks-json, the one the smoke test runs the app on.
  # `nix run .#meetily-obs-hook-test` checks the hook itself against a real
  # OBS (the user's own recording left alone, a dead Meetily's leftover
  # recording stopped, ...).
  #
  # One-time setup: open OBS once and finish or skip its setup wizard. Until
  # then the start hook fails loudly (the wizard holds recording back). No
  # source to add: the hook records its own "Meetily meeting" scene, the
  # meeting's window or the whole screen (obs-meeting-window.py).
  #
  # The hook leaves OBS's recording folder set to the meeting's video/: OBS's
  # own recordings go to the last meeting's video/ folder until you pick
  # another in OBS (Settings > Output), and the next meeting's start stops
  # such a recording as one an earlier Meetily left running.
  config.xdg.dataFile."Meetily/hooks.json".source = pkgs.meetily-obs-hooks-json;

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
