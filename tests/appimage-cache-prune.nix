{ pkgs, pruneScript, deployedExecStart }:
# Contract harness for appimage-cache-prune: what it removes and what it must
# keep, on fixture extractions laid out the way appimage-run writes them.
pkgs.runCommand "appimage-cache-prune-contract"
{
  nativeBuildInputs = [ pruneScript pkgs.coreutils pkgs.gnugrep ];
  inherit deployedExecStart;
} (import ../lib/script.nix ./appimage-cache-prune-contract.sh {
  pruneScript = pruneScript;
})
