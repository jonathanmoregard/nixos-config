# security-batch-research-agent: runtime harness for the research-agent
# sweep (modules/nixos/security-batch/research-agent.sh). No VM, no NVD:
# vulnix and systemd-analyze are fakes on PATH driven by files. Exit 0 is
# clean or seeded, 1 a new high CVE or a score regression, 3 a tool error;
# the cases are in security-batch-research-agent-harness.sh.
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
