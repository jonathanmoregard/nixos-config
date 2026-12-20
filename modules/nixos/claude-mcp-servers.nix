# The MCP servers Claude Code may start on this host, with their final argv.
# claude-mcp-policy.nix turns this into the managed allowlist and the list
# claude-mcp-import.nix mirrors into ~/.claude.json.
{ config, lib, pkgs, ... }:
let
  python3 = "/run/current-system/sw/bin/python3";
  runtime = "/var/lib/claude-runtime/checkout/runtime";
  served = dir: timeout: {
    command = python3;
    args = [ "${runtime}/mcps/${dir}/server.py" ];
    inherit timeout;
  };
in
{
  imports = [ ./claude-mcp-policy.nix ];

  claude.mcp = {
    enable = true;

    servers = {
      research-agent = {
        command = "${pkgs.research-agent-mcp}/bin/research-agent-mcp";
        env.RESEARCH_AGENT_TIMEOUT = "5700";
        timeout = 6000000;
      };
      home-assistant.command = "${pkgs.ha-mcp}/bin/ha-mcp";
      aggregator.command = "${pkgs.aggregator}/bin/aggregator-mcp";
      github = {
        command = "${pkgs.github-mux}/bin/github-mux";
        timeout = 600000;
      };
      reddit.command = "${pkgs.mcp-server-reddit}/bin/mcp-server-reddit";
      # Direct, not the claude.ai connector: OAuth once via /mcp.
      ticktick = {
        type = "http";
        url = "https://mcp.ticktick.com";
      };
      # Tasker's bridge to the phone. The script stays in $HOME because the
      # phone rewrites it on Tasker updates and its pairing key sits beside it.
      tasker = {
        command = "${pkgs.nodejs_22}/bin/node";
        args = [ "/home/jonathan/.tasker-mcp/78796591/tasker-mcp.js" "serve" ];
        literalArgs = [ "serve" ];
        writablePathArgs = [ "/home/jonathan/.tasker-mcp/78796591/tasker-mcp.js" ];
        timeout = 600000;
      };
      git_broker = {
        command = "${pkgs.git-broker-mcp}/bin/git-broker-mcp";
        timeout = 600000;
      };
      # Covers maxQueueSec + SETUP_BOUND_SEC + the longest run (agent-e2e-broker/server.mts).
      agent_e2e_broker = {
        command = "${pkgs.agent-e2e-broker-mcp}/bin/agent-e2e-broker-mcp";
        timeout = 7260000;
      };
      jobs_broker = {
        command = "${pkgs.jobs-broker-mcp}/bin/jobs-broker-mcp";
        timeout = 600000;
      };
      # The advisor's and the smoke tester's verdict tools. The commit-status
      # hooks record what they submit and post the artl/smoke commit statuses.
      # Replaces artl_broker (claude-config PR 153, never merged).
      artl_verdict.command = "${pkgs.commit-status-mcp}/bin/commit-status-mcp";
      # Opens long text (commands, message drafts) in Xed as an unsaved
      # document.
      xed_draft.command = "${pkgs.xed-draft-mcp}/bin/xed-draft-mcp";
      # Flashes the Corne keyboard from a hex the session compiled in its
      # sandbox, which has no /dev/ttyACM*. Starts a hardened systemd user
      # unit and returns at once; the user presses reset on each half.
      flash_broker.command = "${pkgs.flash-broker-mcp}/bin/flash-broker-mcp";
    };

    extraAllowedCommands = [
      [ python3 "${runtime}/scripts/dev-mcp/dispatch.py" ]
    ];

    # Anthropic's own endpoint, kept allowed in case a built-in server (e.g.
    # claude-artifacts) is served from it. claude.ai account connectors are off
    # (disableClaudeAiConnectors in the policy); third-party connectors in use
    # are registered above as plain http servers instead.
    connectorUrls = [
      "https://api.anthropic.com/v1/pages/mcp"
    ];
  };

  # The commit-status hooks (claude-artl-record, claude-status-flush,
  # claude-agent-dispatch): claude-config settings.json runs them from
  # /run/current-system/sw/bin, and skips them while they are absent.
  environment.systemPackages = [ pkgs.commit-status-mcp ];
}
