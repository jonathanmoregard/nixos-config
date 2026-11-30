# security-batch-research-agent: runtime harness for the research-agent
# sweep (modules/nixos/security-batch/research-agent.sh). No VM, no NVD:
# vulnix and systemd-analyze are fakes on PATH driven by files.
#
# What must hold:
#   - first run (no previous) seeds: exit 0 whatever it finds;
#   - the same high CVEs as the previous passing run: exit 0;
#   - a new CVE with CVSS >= 7: exit 1, its ID in summary.txt;
#   - a new CVE below 7, or not yet scored: exit 0 (counted, not alerted);
#   - a new CVE listed in accepted.txt: exit 0;
#   - a unit's exposure score rising: exit 1, unless accepted.txt allows it;
#   - vulnix crashing, printing non-JSON, or skipping over half the
#     closure, or systemd-analyze giving no score: exit 3 — and the other step still ran;
#   - summary.txt never carries vulnix's free-text descriptions.
#
# Run: nix build .#checks.x86_64-linux.security-batch-research-agent -L
{ pkgs, runnerScript, runnerPackage }:
let
  fakeVulnix = pkgs.writeShellScript "vulnix" (builtins.readFile ./vulnix.sh);
  # Closure size; vulnix's skip lines come from FAKE_DIR/skipped (default 0).
  fakeNixStore = pkgs.writeShellScript "nix-store" ''
    seq "$(cat "$FAKE_DIR/closure" 2>/dev/null || echo 500)"
  '';
  fakeAnalyze = pkgs.writeShellScript "systemd-analyze" (builtins.readFile ./systemd-analyze.sh);
in
pkgs.runCommand "security-batch-research-agent-harness"
  {
    nativeBuildInputs = [ pkgs.bash pkgs.jq pkgs.gawk pkgs.gnugrep pkgs.gnused pkgs.coreutils ];
  } (import ../lib/script.nix ./security-batch-research-agent-harness.sh {
    runnerPackage = runnerPackage;
    fakeVulnix = fakeVulnix;
    fakeAnalyze = fakeAnalyze;
    fakeNixStore = fakeNixStore;
    runnerScript = runnerScript;
  })
