{ pkgs }:
# Beeper's launcher; home/beeper.nix runs it from the menu and at login, and
# tests/beeper-launch.nix holds it to its contract. home/beeper-launch.sh
# says why Beeper needs one. `image` and `icon` are paths under the home
# directory, for the entries and the test that name the same files.
let
  image = ".local/share/beeper/Beeper.AppImage";
  icon = ".local/share/beeper/icon.png";
  # The libraries of appimage-run's FHS environment, as one directory for
  # nix-ld: buildFHSEnv's base (the gcc runtime, xz) plus the AppImage set.
  # Several packages ship the same library file; any copy serves.
  fhs = pkgs.appimageTools.defaultFhsEnvArgs;
  libs = pkgs.buildEnv {
    name = "beeper-appimage-libs";
    paths = map pkgs.lib.getLib (
      [ pkgs.stdenv.cc.cc pkgs.xz ] ++ fhs.targetPkgs pkgs ++ fhs.multiPkgs pkgs
    );
    pathsToLink = [ "/lib" ];
    ignoreCollisions = true;
  };
in
pkgs.writeShellApplication {
  name = "beeper";
  runtimeInputs = [ pkgs.coreutils ];
  text = import ../lib/script.nix ./beeper-launch.sh {
    libs = "${libs}/lib";
    inherit image icon;
  };
  passthru = { inherit image icon; };
}
