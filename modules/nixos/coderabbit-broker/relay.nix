# coderabbit-broker-mcp: what Claude Code's MCP registration runs, as
# jonathan. It holds nothing: it splices its stdio to the broker's socket,
# where server.py runs as `coderabbit` (./default.nix), until either side
# closes. Same shape as home/github-app-mcp.nix's relay.
{ pkgs }:
let
  sockets = import ./sockets.nix;
in
pkgs.writeShellApplication {
  name = "coderabbit-broker-mcp";
  runtimeInputs = [ pkgs.socat ];
  text = ''
    exec socat STDIO UNIX-CONNECT:${sockets.mcp}
  '';
}
