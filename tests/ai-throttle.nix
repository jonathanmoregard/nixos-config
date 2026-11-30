# Not a VM lane: runtime-invocation harness for scripts/host-telemetry.py.
# Builds fake /sys, cgroup and /proc trees, drives the script's `--once` mode
# twice and checks the sensor fields, the memory fields, the per-unit CPU delta
# between the samples, and that one JSON line is appended per sample. Seconds.
{ pkgs }:
pkgs.runCommand "ai-throttle-check" {
  nativeBuildInputs = [ pkgs.python3 pkgs.jq pkgs.coreutils ];
} (import ../lib/script.nix ./ai-throttle-check.sh {
  host_telemetry_py = ../scripts/host-telemetry.py;
})
