{ writeShellApplication, ha-mcp-unwrapped }:
# ha-mcp wrapper: Home Assistant MCP server for Claude Code.
#
# Claude Code spawns `ha-mcp` as a stdio MCP subprocess (registered in
# ~/.claude.json). It configures the Home Assistant instance on
# home-server (smarthome repo) over its tailnet-only HTTPS URL:
# automations, helpers, scenes, backups.
#
# Upstream: github.com/homeassistant-ai/ha-mcp (PyPI `ha-mcp`, MIT).
# Not in nixpkgs; pkgs.ha-mcp-unwrapped (overlays/mcp-servers.nix) builds
# it from the hash-locked pkgs/mcp-servers/ha-mcp/uv.lock. Bump the pin
# and its exclude-newer there together, after reading the changelog.
#
# Credential: a long-lived access token of a dedicated HA admin user
# (`claude`), so it can be revoked in HA without touching anyone's
# login. HA only lets admins edit automations and helpers.
#
# Rollback: ha-mcp backs up each automation/helper/scene before it
# writes it (on by default); those per-edit backups live under
# HAMCP_BACKUP_DIR and restore without an HA restart. Full HA snapshot
# backups go through its `ha_manage_backup` tool; deleting one is off
# by default and an agent cannot switch that on.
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
