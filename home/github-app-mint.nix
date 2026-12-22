{ pkgs }:

# mint-gh-token <config> <token-root> <broker-socket>: refresh every GitHub
# App installation token through the App key broker's token socket, without
# ever seeing the App key or a JWT. Writes, each atomically and mode 0600:
#   <token-root>/<sandbox>/token     per dir with a numeric `repo_id`: scoped
#                                    to that repository (claude-sandbox
#                                    mounts it)
#   <token-root>/host/token          whole personal installation, when
#                                    host/scope reads `installation`
#   <token-root>/host/<owner>/token  each ORG_INSTALLATIONS owner (dir 0700)
# `host` is never a sandbox dir. On failure a file is left as it was, so an
# outage ages tokens into the consumers' staleness limit instead of replacing
# them. One owner's failure does not stop the others but fails the run.
# Tokens never go to the journal.
let
  installations = import ./github-app-installations.nix { inherit pkgs; };
in
pkgs.writeShellApplication {
  name = "mint-gh-token";
  runtimeInputs = with pkgs; [ coreutils jq socat ];
  text = import ../lib/script.nix ./mint-gh-token.sh {
    installations = installations;
  };
}
