{ pkgs }:

# mint-gh-token <config> <token-root> <broker-socket> — refresh every GitHub
# App installation token jonathan's tools read, through the App key broker's
# token socket (modules/nixos/github-app-broker). Runs as jonathan from
# gh-token.service (home/claude-services.nix); it never sees the App key or a
# JWT.
#
#   <token-root>/<sandbox>/token        one per dir holding a numeric
#                                       `repo_id`: a token scoped to that one
#                                       repository of the personal installation
#                                       (claude-sandbox mounts the dir into its
#                                       container)
#   <token-root>/host/token             whole personal installation, when
#                                       host/scope reads `installation`
#   <token-root>/host/<owner>/token     whole installation of each
#                                       ORG_INSTALLATIONS owner (dir 0700)
#
# `host` is reserved: never treated as a sandbox dir. Each token file is
# replaced atomically, mode 0600, and only by a token the broker returned;
# on any failure the previous file is left as it was, so a broker or GitHub
# outage ages tokens into the consumers' fail-closed staleness limit rather
# than replacing them with anything else. One owner's failure does not stop
# the others; any failure fails the run. Tokens never reach the journal: the
# log line names what was minted and the App's reach (selection,
# permissions).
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
