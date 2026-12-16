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
      git_broker = served "git-broker" 600000;
      klaffat-app-runner = served "klaffat-app-runner" 1900000;
      agent_e2e_broker = served "agent-e2e-broker" 3900000;
      jobs_broker = served "jobs-broker" 600000;
      # Opens long text (commands, message drafts) in Xed as an unsaved
      # document. TypeScript run directly: needs node >= 22.18.
      xed_draft = {
        command = "${pkgs.nodejs_22}/bin/node";
        args = [ "${runtime}/mcps/xed-draft/server.mts" ];
      };
      # Flashes the Corne keyboard from a hex the session compiled in its
      # sandbox, which has no /dev/ttyACM*. Starts a hardened systemd user
      # unit and returns at once; the user presses reset on each half.
      flash_broker = {
        command = "${pkgs.nodejs_22}/bin/node";
        args = [ "${runtime}/mcps/flash-broker/server.mts" ];
      };
      # Asks CodeRabbit to review a PR head. The relay holds nothing: the
      # broker runs as `coderabbit` behind a socket (modules/nixos/coderabbit-broker).
      coderabbit_broker = lib.mkIf config.services.coderabbitBroker.serving {
        command = "${import ./coderabbit-broker/relay.nix { inherit pkgs; }}/bin/coderabbit-broker-mcp";
        timeout = 180000;
      };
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
}
