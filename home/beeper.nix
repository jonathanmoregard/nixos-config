{ config, pkgs, ... }:
# How Beeper starts. Beeper installs and updates itself as an AppImage at a
# version-less path (CLAUDE.md, "Known gaps / manual steps"); its launcher
# (home/beeper-launcher.nix) runs that image from the menu and at login.
let
  launcher = import ./beeper-launcher.nix { inherit pkgs; };
  home = config.home.homeDirectory;
  # The menu entry, and through StartupWMClass where the panel finds the
  # icon of Beeper's windows; the launcher keeps that icon file current.
  entry = pkgs.makeDesktopItem {
    name = "Beeper";
    desktopName = "Beeper";
    comment = "Beeper";
    exec = "${launcher}/bin/beeper %U";
    tryExec = "${home}/${launcher.image}";
    icon = "${home}/${launcher.icon}";
    terminal = false;
    categories = [ "Network" "Chat" ];
    mimeTypes = [ "x-scheme-handler/beeper" ];
    startupWMClass = "Beeper";
    startupNotify = true;
  };
in
{
  # Beeper writes its own Beeper.desktop here at every start, running the bare
  # image and, on NixOS, without an icon. This entry takes that name and
  # place; as a link into the store, Beeper's write fails and it only logs
  # it, so this stays the one Beeper entry. force: activation replaces the
  # file Beeper wrote before.
  xdg.dataFile."applications/Beeper.desktop" = {
    source = "${entry}/share/applications/Beeper.desktop";
    force = true;
  };

  # GIO and xdg-mime resolve schemes through mimeapps.list and mimeinfo.cache,
  # not the entry's MimeType, and Beeper's own xdg-mime call never runs.
  xdg.mimeApps.defaultApplications."x-scheme-handler/beeper" = "Beeper.desktop";

  # Beeper's own open-at-login setting does nothing on Linux, so the
  # autostart entry lives here. TryExec skips it until the AppImage is there.
  home.file.".config/autostart/beeper.desktop".text = ''
    [Desktop Entry]
    Type=Application
    Name=Beeper
    Exec=${launcher}/bin/beeper
    TryExec=${home}/${launcher.image}
    Hidden=false
    X-GNOME-Autostart-enabled=true
  '';
}
