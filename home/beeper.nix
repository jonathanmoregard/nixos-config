{ config, pkgs, ... }:
# How Beeper starts. Beeper installs and updates itself as an AppImage at a
# version-less path (CLAUDE.md, "Known gaps / manual steps"); its launcher
# (home/beeper-launcher.nix) runs that image from the menu and at login.
let
  launcher = import ./beeper-launcher.nix { inherit pkgs; };
  dir = "${config.home.homeDirectory}/.local/share/beeper";
in
{
  # The menu entry. Through StartupWMClass it is also where the panel finds
  # the icon of Beeper's windows; the launcher keeps that icon file current.
  # The fields follow the entry inside the image. TryExec hides the entry
  # until the AppImage is there.
  xdg.desktopEntries.beeper = {
    name = "Beeper";
    comment = "Beeper";
    exec = "${launcher}/bin/beeper %U";
    icon = "${dir}/icon.png";
    terminal = false;
    categories = [ "Network" ];
    mimeType = [ "x-scheme-handler/beeper" ];
    settings = {
      TryExec = "${dir}/Beeper.AppImage";
      StartupWMClass = "Beeper";
    };
  };

  # Beeper's own open-at-login setting does nothing on Linux, so the
  # autostart entry lives here. TryExec skips it until the AppImage is there.
  home.file.".config/autostart/beeper.desktop".text = ''
    [Desktop Entry]
    Type=Application
    Name=Beeper
    Exec=${launcher}/bin/beeper
    TryExec=${dir}/Beeper.AppImage
    Hidden=false
    X-GNOME-Autostart-enabled=true
  '';
}
