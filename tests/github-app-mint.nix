# github-app-mint — scenario harness for mint-gh-token (home/github-app-mint.nix),
# the jonathan-side token refresher behind gh-token.service. A fake App key
# broker on a unix socket answers `<app_id> <installation_id> [<repo_id>]`
# with tok-<installation>[-<repo>] (installations listed in ./fail answer like
# a GitHub refusal), so nothing here touches a key, the network or a real
# token cache. vm-base drives the real broker end to end.
# Boots nothing; runs in seconds.
#
# Run: nix build .#checks.x86_64-linux.github-app-mint -L
{ pkgs }:

let
  mint = import ../home/github-app-mint.nix { inherit pkgs; };

  fakeBroker = pkgs.writeShellApplication {
    name = "fake-github-app-broker";
    runtimeInputs = [ pkgs.coreutils ];
    text = builtins.readFile ./fake-github-app-broker.sh;
  };
in
pkgs.runCommand "github-app-mint-harness"
  {
    nativeBuildInputs = with pkgs; [ bash coreutils findutils gnugrep socat ];
  } (import ../lib/script.nix ./github-app-mint-harness.sh {
    fakeBroker = fakeBroker;
    mint = mint;
  })
