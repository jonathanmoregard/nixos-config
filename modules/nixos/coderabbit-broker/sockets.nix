# Where the CodeRabbit nudge broker (./default.nix) listens. Imported by the
# module and by the relay (./relay.nix) Claude Code's MCP registration runs.
# The MCP stdio stream, both directions, one session per connection.
{
  mcp = "/run/coderabbit-broker/mcp.sock";
}
