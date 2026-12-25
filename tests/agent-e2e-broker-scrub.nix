# Not a VM lane: the packaged agent-e2e-broker's post-campaign scrub, as the
# broker runs it (--require-redaction), on a run dir holding one harmless
# file. The scrub loads its redaction client from the package's own tree;
# without it every run file is withheld.
#
# Run: nix build .#checks.x86_64-linux.agent-e2e-broker-scrub -L
{ pkgs }:
pkgs.runCommand "agent-e2e-broker-scrub" {
  nativeBuildInputs = [ pkgs.python3 pkgs.secret-redact ];
} (import ../lib/script.nix ./agent-e2e-broker-scrub.sh {
  server_dir = "${pkgs.agent-e2e-broker-mcp.tree}/share/claude-config/mcps/agent-e2e-broker";
})
