# security-batch-dependency-health: runtime harness for the nightly
# dependency-health check (modules/nixos/security-batch/dependency-health.sh).
# No VM, no network: `gh-token` is a fake that mints a token per App
# installation only for the provisioned key, and `gh` a fake that answers the
# installation's repository listing and per-repo REST endpoints from fixture
# files, filters runs by the query the way GitHub does, and answers 401 unless
# the token is the one minted for the installation on the endpoint's owner.
#
# What must hold:
#   - every repo clean: exit 0;
#   - an open Dependabot alert: exit 1, repo and severity in summary.txt,
#     every page of alerts counted;
#   - a Dependabot PR older than 7 days, or one whose latest run of some
#     workflow failed: exit 1; a young green one, a rerun that went green,
#     and a human's old PR are not findings;
#   - the latest completed scheduled run of an active workflow on the default
#     branch failed: exit 1, even while a newer run is queued or running; an
#     older failure, a feature-branch failure, and a deleted workflow's
#     failure are not;
#   - alerts disabled (the API says so): a finding, exit 1;
#   - repositories are discovered from each installation; archived repos are
#     skipped, and one owner's listing failure does not hide the other owner;
#   - each owner's repos are read with that owner's installation token;
#   - App not provisioned (no key, no app id), an owner with no installation,
#     a key GitHub rejects, a wrong installation id, a 403 that is not
#     "disabled", network failure, malformed JSON: exit 3 naming the repo —
#     never a clean pass — and the other repos are still checked;
#   - summary.txt stays within the framework's character set and 200 chars;
#     the token never reaches argv; GitHub free text never reaches summary.txt.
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
