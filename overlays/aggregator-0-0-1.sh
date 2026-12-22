mkdir -p "$out/bin"
# secret-redact on PATH: ingest and `aggregator rescrub` scrub through it and
# fail closed without it; a systemd unit's PATH is too minimal to rely on.
makeWrapper "@venv@/bin/aggregator" "$out/bin/aggregator" \
  --prefix PYTHONPATH : "@spacyModel@/@sitePackages@" \
  --prefix PATH : "@secret_redact@/bin"

# The path every Claude/Codex manifest and the schema-health probe resolve;
# each pane runs a small stdio bridge to the backend. No fallback: a lost
# backend must show, not rebuild GiB of model state in every pane.
makeWrapper "@venv@/bin/aggregator-mcp" "$out/bin/aggregator-mcp" \
  --prefix PYTHONPATH : "@spacyModel@/@sitePackages@" \
  --set AGGREGATOR_MCP_BACKEND_URL "http://127.0.0.1:8765/mcp" \
  --set FASTMCP_CLIENT_INIT_TIMEOUT "10" \
  --run 'export AGGREGATOR_MCP_BACKEND_TOKEN_FILE="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/aggregator-mcp/token"'

# Same artifact, opposite role: with the proxy URL unset, this process is the
# real tool server and holds the model state once.
makeWrapper "@venv@/bin/aggregator-mcp" "$out/bin/aggregator-mcp-backend" \
  --prefix PYTHONPATH : "@spacyModel@/@sitePackages@" \
  --unset AGGREGATOR_MCP_BACKEND_URL \
  --set FASTMCP_TRANSPORT "http" \
  --set FASTMCP_HOST "127.0.0.1" \
  --set FASTMCP_PORT "8765" \
  --run 'export AGGREGATOR_MCP_BACKEND_TOKEN_FILE="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/aggregator-mcp/token"'

# Must sit in the same bin/ as aggregator-mcp: the SessionStart hook finds it
# as a sibling of the aggregator-mcp that ~/.claude.json names.
makeWrapper "@venv@/bin/aggregator-schema-probe" "$out/bin/aggregator-schema-probe" \
  --prefix PYTHONPATH : "@spacyModel@/@sitePackages@"
