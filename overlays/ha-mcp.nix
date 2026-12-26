{ writeShellApplication, ha-mcp-unwrapped }:
# ha-mcp: the Home Assistant MCP server, spawned by Claude Code over stdio
# (~/.claude.json), configuring the HA instance on home-server (smarthome repo)
# over its tailnet-only URL.
#
# pkgs.ha-mcp-unwrapped (overlays/mcp-servers.nix) builds it from
# pkgs/mcp-servers/ha-mcp/uv.lock; bump the pin and its exclude-newer together.
# The token belongs to a dedicated HA admin user (`claude`), revocable without
# touching anyone's login; HA only lets admins edit automations and helpers.
let
  tokenFile = "/run/agenix/home-assistant-mcp-token";
in
writeShellApplication {
  name = "ha-mcp";
  text = import ../lib/script.nix ./ha-mcp.sh {
    tokenFile = tokenFile;
    ha_mcp_unwrapped = ha-mcp-unwrapped;
  };
}
