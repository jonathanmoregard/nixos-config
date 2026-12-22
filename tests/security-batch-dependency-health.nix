# security-batch-dependency-health: runtime harness for the nightly
# dependency-health check (modules/nixos/security-batch/dependency-health.sh).
# No VM, no network: `gh-token` is a fake that mints a token per App
# installation only for the provisioned key, and `gh` a fake that answers the
# installation's repository listing and per-repo REST endpoints from fixture
# files, filters runs by the query the way GitHub does, and answers 401 unless
# the token is the one minted for the installation on the endpoint's owner.
# Exit 0 is clean, 1 a finding, 3 a tool error, which never passes as clean.
# The cases are in security-batch-dependency-health-harness.sh.
#
# Run: nix build .#checks.x86_64-linux.security-batch-dependency-health -L
{ pkgs, runnerScript, runnerPackage }:
let
  # GitHub's truth: the installation id on owner <o> is `cksum` of <o>.
  fakeGhToken = pkgs.writeShellScript "gh-token" (builtins.readFile ./gh-token.sh);
  fakeGh = pkgs.writeShellScript "gh" (builtins.readFile ./gh.sh);
in
pkgs.runCommand "security-batch-dependency-health-harness"
  {
    nativeBuildInputs = [ pkgs.bash pkgs.jq pkgs.gnugrep pkgs.gnused pkgs.coreutils ];
  } (import ../lib/script.nix ./security-batch-dependency-health-harness.sh {
    runnerPackage = runnerPackage;
    fakeGh = fakeGh;
    fakeGhToken = fakeGhToken;
    runnerScript = runnerScript;
  })
