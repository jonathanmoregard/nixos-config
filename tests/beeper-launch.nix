{ pkgs, launcher, deployedMenuExec, deployedAutostart }:
# Contract harness for Beeper's launcher (home/beeper-launch.sh), run against
# a stand-in image: it takes the icon out of a new image and leaves a current
# one alone, a failed extraction never blocks the start, and the image runs
# with its arguments and the extra libraries.
pkgs.runCommand "beeper-launch-contract"
{
  nativeBuildInputs = [ launcher pkgs.coreutils pkgs.gnugrep ];
  inherit deployedMenuExec deployedAutostart;
} (import ../lib/script.nix ./beeper-launch-contract.sh {
  launcher = launcher;
  runtimeShell = pkgs.runtimeShell;
})
