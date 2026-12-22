if [[ ! -r @tokenFile@ || ! -s @tokenFile@ ]]; then
  echo "ha-mcp: @tokenFile@ is missing or empty; create the agenix secret home-assistant-mcp-token" >&2
  exit 1
fi
HOMEASSISTANT_TOKEN=$(< @tokenFile@)
export HOMEASSISTANT_TOKEN
export HOMEASSISTANT_URL=https://home-server.tailbebb40.ts.net
state="${XDG_STATE_HOME:-$HOME/.local/state}/ha-mcp"
export HA_MCP_CONFIG_DIR="$state" HAMCP_BACKUP_DIR="$state/backups"
# Pinned off here because an env var outranks ha-mcp's own
# override files, which any process of this user could write.
export ENABLE_BETA_FEATURES=false ENABLE_CODE_MODE=false \
  HAMCP_ENABLE_FILESYSTEM_TOOLS=false ENABLE_SNAPSHOT_DELETE=false
# Stdio mode otherwise spawns a localhost settings web server
# that outlives the session. Tools are configured here instead.
export HA_MCP_DISABLE_SETTINGS_UI=1
# The version is pinned in the overlay; no PyPI polling.
export HA_MCP_DISABLE_UPDATE_CHECK=1 FASTMCP_CHECK_FOR_UPDATES=off
# HA is upgraded through the smarthome repo, never from HA itself.
export DISABLED_TOOLS=ha_manage_updates
exec @ha_mcp_unwrapped@/bin/ha-mcp "$@"
