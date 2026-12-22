{ pkgs }:

# add-secret: adds an agenix-rekey secret in one command (edit host file,
# encrypt, rekey, commit, push, PR). Merging stays a click in the GitHub UI.
#
# Env overrides for the test harness only (tests/add-secret-smoke.nix):
#   ADD_SECRET_TEST_MODE=1   skip nix eval, rekey and git/gh (nix sandbox)
#   ADD_SECRET_SKIP_GIT=1    real eval and rekey, no commit/push/PR; the caller
#                            reverts the workspace afterwards
#   ADD_SECRET_MARKER=<str>  override the host-file insertion marker
#   ADD_SECRET_STDIN_OK=1    prompt mode without /dev/tty: one stdin read, no
#                            confirmation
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
