# wait-for-github: runtime harness for home/wait-for-github.nix, the bounded
# network wait before gh-token.service mints. The build sandbox has loopback
# only, so a listening port stands for GitHub reachable and a closed one for
# GitHub not back yet after resume. Every path must exit 0: the wait may delay
# the mint, never fail it.
#
# Run: nix build .#checks.x86_64-linux.wait-for-github -L
{ pkgs }:

pkgs.runCommand "wait-for-github-harness"
  {
    nativeBuildInputs = with pkgs; [ bash coreutils gnugrep python3 ];
  } (import ../lib/script.nix ./wait-for-github-harness.sh {
    waitForGithub = import ../home/wait-for-github.nix { inherit pkgs; };
    tcp_listener_py = ./lib/tcp-listener.py;
  })
