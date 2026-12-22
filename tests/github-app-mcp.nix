# github-app-mcp: runs the real GitHub MCP wrapper against a fake relay that
# records the header it would send to the App key broker's MCP socket
# (modules/nixos/github-app-broker). The broker side is vm-base's.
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
