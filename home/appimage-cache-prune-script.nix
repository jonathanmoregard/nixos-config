{ pkgs }:
# The pruner itself; home/appimage-cache-prune.nix runs it, and
# tests/appimage-cache-prune.nix holds it to its contract.
pkgs.writeShellApplication {
  name = "appimage-cache-prune";
  runtimeInputs = with pkgs; [ coreutils findutils gnugrep ];
  text = import ../lib/script.nix ./appimage-cache-prune.sh { };
}
