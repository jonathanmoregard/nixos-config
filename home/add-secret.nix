{ pkgs }:

# add-secret — one-command wrapper for adding a new agenix-rekey secret.
#
# Collapses the manual flow documented in
# ~/.claude/skills/nixos-agenix-secret/SKILL.md (edit host file →
# `edit-view -- edit` → `rekey` → git add/commit/push/PR) into a single
# invocation.
#
# The human still has to click MERGE in the GitHub UI — that's the
# deliberate gesture per the nixos-deploy pipeline; every secret change
# is auto-deployed on merge, and the click stays a conscious step.
#
# Env overrides — FOR THE TEST HARNESS ONLY (tests/add-secret-smoke.nix
# and the manual pre-PR smoke on real dellan). Production invocations
# must not set these:
#   ADD_SECRET_TEST_MODE=1      skip `nix eval`, `rekey`, git/gh — used
#                               to exercise validation + insertion in
#                               the nix sandbox where those network
#                               / eval-time steps can't run
#   ADD_SECRET_SKIP_GIT=1       run the real nix eval + rekey but skip
#                               the git commit + push + gh pr create.
#                               Used to smoke the happy path against
#                               the real flake without opening a bogus
#                               PR; the caller is expected to revert
#                               the workspace afterwards.
#   ADD_SECRET_MARKER=<str>     override the host-file insertion marker
#                               (defaults to `# add-secret:insert-here`)
#   ADD_SECRET_STDIN_OK=1       allow prompt-mode without /dev/tty
#                               (harness synthesises stdin — never set
#                               interactively; kills the confirm-reentry
#                               safety)
let
  # `gh pr create` authenticates as the GitHub App (home/gh-host-token.nix),
  # never through the founder's keyring credential.
  ghHost = import ./gh-host-token.nix { inherit pkgs; };
in
pkgs.writeShellApplication {
  name = "add-secret";
  runtimeInputs = with pkgs; [
    age
    git
    ghHost.gh
    wl-clipboard
    xclip
    coreutils
    gnugrep
    gnused
    gawk
  ];
  text = builtins.readFile ./add-secret.sh;
}
