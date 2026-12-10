# Lakera Guard tuned-policy project (not a secret — see
# home/lakera.nix). injection_scanner/lakera.py sends
# payload["project_id"] when this is set, selecting the tuned
# L3 project policy instead of the account default.
export LAKERA_PROJECT_ID=@lakeraProjectId@

# Model Armor, the second L2 vendor (see home/model-armor.nix).
# Path only: modelarmor.py reads the service-account key itself.
export MODEL_ARMOR_CREDENTIALS_FILE=/run/agenix/model-armor-sa-key
export MODEL_ARMOR_PROJECT=@project@
export MODEL_ARMOR_LOCATION=@location@
export MODEL_ARMOR_TEMPLATE=@template@

# Host-to-VM SSH private key. The mcp_server reads this lazily
# in _ssh_settings(); we only need to point it at the agenix
# decrypt path. Override-friendly: a caller exporting
# RESEARCH_SSH_KEY before us wins.
export RESEARCH_SSH_KEY="${RESEARCH_SSH_KEY:-/run/agenix/research-agent-host-key}"

# injection-scanner L2 posts to Lakera Guard with stdlib urllib,
# which verifies TLS against Python's default CA paths. The
# uv-managed CPython finds no CA bundle on NixOS (no cafile;
# the /etc/ssl/certs capath fallback needs hash-named symlinks
# NixOS doesn't provide), so cert verify fails and the
# fail-closed boot smoke rejects with lakera_unavailable:URLError
# — server exits 2 before binding stdio. Point stdlib SSL at the
# system bundle. The Anthropic/OpenAI SDKs bundle certifi and
# never hit this, which is why only the urllib call breaks.
export SSL_CERT_FILE="${SSL_CERT_FILE:-/etc/ssl/certs/ca-bundle.crt}"

# Liveness heartbeat the microvm watchdog reads to tell "busy" from
# "dead". While a research call is dialing the VM the MCP touches
# this file; the watchdog (research-agent-microvm-healthcheck.nix)
# treats a fresh heartbeat as "busy, don't restart", so it no longer
# kills a legitimately-running agent (2026-07-30: 93 mid-run
# restarts in 2 days). The /run/research-agent dir is created
# jonathan-owned by a tmpfiles rule in the healthcheck module;
# writer (here) and reader (watchdog) agree on this exact path.
export RESEARCH_ACTIVITY_FILE="${RESEARCH_ACTIVITY_FILE:-/run/research-agent/active}"

# The server defaults reports/ to its own source tree, which is now
# the read-only store; keep writing where the checkout run did.
export RESEARCH_REPORTS_DIR="${RESEARCH_REPORTS_DIR:-$HOME/Repos/research-agent/reports}"

# research-broker admin socket (0600 jonathan): the dual-mode MCP
# server registers each broker-mode dial here (research-agent
# docs/egress-broker.md §2.4). Override-friendly like the others.
export RESEARCH_BROKER_ADMIN="${RESEARCH_BROKER_ADMIN:-/run/research-broker/admin.sock}"

# Research VM slot count. Not overridable, so the drained roll always
# locks every slot the MCP uses; research-vm-roll.nix asserts this
# package's `slots` equals the researchAgent.slots option.
export RESEARCH_SLOTS=@slots@

# The log the dual-mode server.py (the one that writes G3's protocol
# marker) writes, resolved as it resolves it: RESEARCH_AGENT_LOG, else
# $XDG_STATE_HOME/research-agent/server.log, else ~/.local/state/... .
# Labelled on the python command line below, where G3
# (research-mcp-protocheck, research-vm-roll.nix) reads it for every live
# MCP process: their environ is unreadable to it (non-dumpable). Not
# exported: older server.py takes RESEARCH_AGENT_LOG for its own rotating
# ~/.cache log. A -X option reaches sys._xoptions only, never the
# server's argv.
server_log="${RESEARCH_AGENT_LOG:-${XDG_STATE_HOME:-$HOME/.local/state}/research-agent/server.log}"

# The bootstrap is the final process. It disables dumpability before
# reading agenix, then runs mcp_server.server in-process; this shell
# never receives a secret value.
exec @venv@/bin/python3 -X "research_agent_log=$server_log" @researchAgentMcpBootstrap@ "$@"
