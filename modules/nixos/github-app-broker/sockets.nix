# Where the GitHub App key broker (./default.nix) listens. Imported by the
# broker and by its jonathan-side clients (gh-token.service in
# home/claude-services.nix, home/github-app-mcp.nix), so the paths have one
# home.
{
  token = "/run/github-app/token.sock";
  mcp = "/run/github-app/mcp.sock";
}
