# Not a VM lane: runs scripts/host-telemetry.py's `--once` mode twice against
# fake /sys, cgroup and /proc trees and checks the JSON samples it appends.
{ pkgs }:
pkgs.runCommand "ai-throttle-check" {
  nativeBuildInputs = [ pkgs.python3 pkgs.jq pkgs.coreutils ];
} (import ../lib/script.nix ./ai-throttle-check.sh {
  host_telemetry_py = ../scripts/host-telemetry.py;
})
