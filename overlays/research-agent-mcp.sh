# Lakera Guard tuned-policy project (not a secret; home/lakera.nix):
# injection_scanner/lakera.py sends it as project_id, selecting the tuned
# policy over the account default.
export LAKERA_PROJECT_ID=@lakeraProjectId@

# Model Armor, the second L2 vendor (see home/model-armor.nix).
# Path only: modelarmor.py reads the service-account key itself.
export MODEL_ARMOR_CREDENTIALS_FILE=/run/agenix/model-armor-sa-key
export MODEL_ARMOR_PROJECT=@project@
export MODEL_ARMOR_LOCATION=@location@
export MODEL_ARMOR_TEMPLATE=@template@

# Host-to-VM SSH key, read lazily by the server's _ssh_settings(). A caller's
# own RESEARCH_SSH_KEY wins.
export RESEARCH_SSH_KEY="${RESEARCH_SSH_KEY:-/run/agenix/research-agent-host-key}"

# injection-scanner L2 calls Lakera through stdlib urllib, and the uv-managed
# CPython finds no CA bundle on NixOS, so the fail-closed boot smoke would stop
# the server. The Anthropic/OpenAI SDKs bundle certifi and are unaffected.
export SSL_CERT_FILE="${SSL_CERT_FILE:-/etc/ssl/certs/ca-bundle.crt}"

# Heartbeat the microvm watchdog reads: a fresh file means busy, so it does not
# restart a running agent (research-agent-microvm-healthcheck.nix, which also
# creates the directory).
export RESEARCH_ACTIVITY_FILE="${RESEARCH_ACTIVITY_FILE:-/run/research-agent/active}"

# The server defaults reports/ to its own source tree, the read-only store here.
export RESEARCH_REPORTS_DIR="${RESEARCH_REPORTS_DIR:-$HOME/Repos/research-agent/reports}"

# research-broker admin socket (0600 jonathan): the MCP server registers each
# research call here and hands the per-run token it gets to the VM.
export RESEARCH_BROKER_ADMIN="${RESEARCH_BROKER_ADMIN:-/run/research-broker/admin.sock}"

# The bootstrap reads the secrets; this shell never sees one.
exec @venv@/bin/python3 @researchAgentMcpBootstrap@ "$@"
