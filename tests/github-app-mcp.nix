# github-app-mcp — runtime-invocation harness for the GitHub MCP wrapper. It
# drives the real wrapper text against a fake relay that records the header
# the wrapper would send to the App key broker's MCP socket
# (modules/nixos/github-app-broker), exercising fail-closed config parsing,
# inert parsing, personal/org installation routing and header construction.
# The broker side (key, allowlist, server) is exercised by vm-base.
# Boots nothing; runs in seconds.
#
# Run: nix build .#checks.x86_64-linux.github-app-mcp -L
{ pkgs, deployedBin }:

let
  fakeRelay = pkgs.writeShellApplication {
    name = "github-app-mcp-relay";
    runtimeInputs = [ pkgs.coreutils ];
    text = builtins.readFile ./github-app-mcp-relay.sh;
  };
  wrapper = import ../home/github-app-mcp.nix {
    inherit pkgs;
    relay = fakeRelay;
  };
in
pkgs.runCommand "github-app-mcp-harness"
  {
    inherit deployedBin;
    tool = "${wrapper}/bin/github-app-mcp-server";
    nativeBuildInputs = with pkgs; [ bash coreutils gnugrep ];
  } (builtins.readFile ./github-app-mcp-harness.sh)
