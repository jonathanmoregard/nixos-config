# Not a VM lane: every packaged TypeScript MCP wrapper starts and answers
# initialize + tools/list (the builds never run node, so a pin bump that
# breaks startup would otherwise ship green), and the files the servers open
# outside their own directory are in the tree. github-mux is covered in vm-base,
# where its child binary exists.
#
# Run: nix build .#checks.x86_64-linux.mcp-wrappers-start -L
{ pkgs }:
pkgs.runCommand "mcp-wrappers-start" {
  nativeBuildInputs = [ pkgs.python3 ];
} (import ../lib/script.nix ./mcp-wrappers-start.sh {
  smoke_py = ./mcp-stdio-smoke.py;
  tree = "${pkgs.claude-mcps}/share/claude-config";
  wrappers = pkgs.lib.concatMapStringsSep " " (w: "${pkgs.${w}}/bin/${w}") [
    "git-broker-mcp"
    "agent-e2e-broker-mcp"
    "jobs-broker-mcp"
    "smarthome-ssh-mcp"
    "xed-draft-mcp"
    "flash-broker-mcp"
  ];
})
