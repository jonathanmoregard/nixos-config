{ pkgs, launcher, deployedMenu, deployedAutostart }:
# Contract harness for Beeper's launcher (home/beeper-launch.sh), run against
# a stand-in image: it takes the icon out of a new image and leaves a current
# one alone, a failed extraction or cleanup never blocks the start, and the
# image runs with its arguments and the extra libraries.
pkgs.runCommand "beeper-launch-contract"
{
  nativeBuildInputs = [ launcher pkgs.coreutils pkgs.gnugrep pkgs.findutils ];
  inherit deployedMenu deployedAutostart;
} (import ../lib/script.nix ./beeper-launch-contract.sh {
  launcher = launcher;
  image = launcher.image;
  icon = launcher.icon;
  runtimeShell = pkgs.runtimeShell;
})
