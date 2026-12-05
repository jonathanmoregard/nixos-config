# CodeRabbit nudge broker: agents may ask CodeRabbit to review a PR's
# current head, and never hold the API key.
#
# server.py, the one-tool MCP server (`request_review(repo, pr)`, on the
# official mcp SDK and httpx), runs as the `coderabbit` system user, one
# instance per connection to a root-owned unix socket only
# `coderabbit-broker-clients` may connect to (lib/socket-broker.nix, the
# github-app-broker pattern). Claude Code reaches it through a store-path
# socat relay (./relay.nix, registered in ../claude-mcp-servers.nix). The
# key reaches it as the systemd credential `coderabbit-key` (LoadCredential):
# the secret file stays root 0400, and only the service instance sees its
# copy. The broker keeps no state.
#
# ── Where the key lives ───────────────────────────────────────────────
#
# secrets/coderabbit-broker-key.age, encrypted straight to tuxedo's SSH
# host key (recipients in secrets/secrets.nix) and declared with `file`,
# not `rekeyFile`: agenix-rekey sources are encrypted to jonathan's user
# key, the principal agents run as (see modules/nixos/github-app-broker).
# Until that file exists the broker is not served: no socket, no MCP
# registration, and nothing fails to evaluate. To create it, on tuxedo, from
# a nixos-config worktree root, with a freshly issued agentic key:
#   read -rs KEY && printf '%s' "$KEY" | nix shell nixpkgs#age -c \
#     age -R /etc/ssh/ssh_host_ed25519_key.pub -o secrets/coderabbit-broker-key.age; unset KEY
# then commit it. Revoke the previous key in CodeRabbit's API key settings.
#
# Rotating it: an instance gets its credential copy when it starts and keeps
# it for its connection's life (one Claude Code session), so after deploying
# a new key, stop the running sessions before revoking the old one:
#   sudo systemctl stop 'coderabbit-broker@*.service'
# then restart or reconnect the Claude Code sessions that use the broker.
#
# Invariants: no secret on a command line; nothing derived from the key is
# logged.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.coderabbitBroker;
  sockets = import ./sockets.nix;
  brokers = import ../../../lib/socket-broker.nix;
  repoCiphertext = ../../../secrets/coderabbit-broker-key.age;
  serving = cfg.enable && cfg.keyCiphertext != null;
in
{
  options.services.coderabbitBroker = {
    enable = lib.mkEnableOption "the CodeRabbit nudge broker";
    keyCiphertext = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = if builtins.pathExists repoCiphertext then repoCiphertext else null;
      defaultText = lib.literalExpression
        "../../../secrets/coderabbit-broker-key.age if it exists, else null";
      description = ''
        The CodeRabbit agentic API key, age-encrypted to the host key only.
        The vm-coderabbit-broker lane points this at a fixture.
      '';
    };
    clients = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "jonathan" ];
      description = "Users who may connect to the broker's socket.";
    };
    apiUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://api.coderabbit.ai";
      description = "CodeRabbit REST API base the broker calls; the VM lane points it at a fake.";
    };
    serving = lib.mkOption {
      type = lib.types.bool;
      readOnly = true;
      default = serving;
      description = "Whether the broker is served (enabled, and its ciphertext exists).";
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      users.users.coderabbit = {
        isSystemUser = true;
        group = "coderabbit";
        description = "Holder of the CodeRabbit API key";
      };
      users.groups.coderabbit = { };
      users.groups.coderabbit-broker-clients.members = cfg.clients;
    }

    (lib.mkIf serving {
      age.secrets.coderabbit-broker-key.file = cfg.keyCiphertext;

      systemd.sockets.coderabbit-broker = brokers.brokerSocket {
        clientsGroup = "coderabbit-broker-clients";
        description = "CodeRabbit nudge broker (MCP)";
        path = sockets.mcp;
      };
      systemd.services."coderabbit-broker@" = brokers.sessionService {
        user = "coderabbit";
        description = "CodeRabbit nudge broker MCP session";
        execStart = lib.escapeShellArgs [
          "${pkgs.python3.withPackages (ps: [ ps.mcp ps.httpx ])}/bin/python3"
          "-I"
          "${./server.py}"
          "--api-url"
          cfg.apiUrl
        ];
        extra = {
          LoadCredential = "coderabbit-key:${config.age.secrets.coderabbit-broker-key.path}";
          MemoryMax = "256M";
        };
      };
    })
  ]);
}
