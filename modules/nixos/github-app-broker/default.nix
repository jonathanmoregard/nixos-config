# GitHub App key broker: the App's private key is readable by the
# `github-app` system user only, and every use of it happens in a process
# running as that user. Agents run as jonathan and get what the key is FOR
# over two unix sockets (./sockets.nix) only `clients` may connect to, never
# the key, an App JWT or a way to mint off this host: installation tokens
# capped to `tokenPermissions`, and a github-mcp-server session in lockdown
# mode, which mints its own tokens and so is capped only by the App's
# permissions on GitHub. Request handling: ./programs.nix (harness:
# tests/github-app-broker.nix).
#
# Every process running as a client uid can ask: the broker limits what agents
# do with the key only once they run as their own uids.
#
# No secret ever appears on a command line (/proc/*/cmdline is world-readable);
# nothing derived from the key or a token is logged.
#
# The key is secrets/github-app-key.age, encrypted straight to the host's SSH
# key (recipients in secrets/secrets.nix) and declared with `file`, not
# `rekeyFile`: rekey sources are encrypted to jonathan's user key, the
# principal agents run as. Until that file exists the module refuses to
# evaluate. gh-token.service (home/claude-services.nix) writes the token files
# under ~/.cache/gh-tokens through token.sock.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.githubAppBroker;
  sockets = import ./sockets.nix;
  repoCiphertext = ../../../secrets/github-app-key.age;
  enabled = cfg.keyCiphertext != null;

  programs = import ./programs.nix {
    inherit pkgs;
    inherit (cfg) apiUrl appId allowedOwners tokenPermissions;
  };
  keyPath = config.age.secrets.github-app-key.path;

  # The shared broker pattern (lib/socket-broker.nix), as github-app.
  brokers = import ../../../lib/socket-broker.nix;
  sessionService = args: brokers.sessionService ({ user = "github-app"; } // args);
  brokerSocket = args: brokers.brokerSocket ({ clientsGroup = "github-app-clients"; } // args);
in
{
  options.services.githubAppBroker = {
    # Per host: the ciphertext is encrypted to one host key, so a host
    # that is not a recipient must not declare the secret at all.
    enable = lib.mkEnableOption "the GitHub App key broker";
    keyCiphertext = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = if builtins.pathExists repoCiphertext then repoCiphertext else null;
      defaultText = lib.literalExpression
        "../../../secrets/github-app-key.age if it exists, else null";
      description = ''
        The App private key, age-encrypted to the host key only. Test and
        feature VMs point this at tests/lib/github-app-key-fixture.nix.
      '';
    };
    appId = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = ''
        The GitHub App's numeric id (App settings page, "App ID"). The broker
        signs for this App only; a request naming another is refused.
      '';
    };
    clients = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "jonathan" ];
      description = ''
        Users who may connect to the broker's sockets. Every process running
        as one of them can mint tokens and open MCP sessions.
      '';
    };
    tokenPermissions = lib.mkOption {
      type = lib.types.attrsOf (lib.types.enum [ "read" "write" ]);
      default = {
        actions = "read";
        checks = "read";
        contents = "write";
        issues = "write";
        metadata = "read";
        pull_requests = "write";
        statuses = "read";
        workflows = "write";
      };
      description = ''
        The ceiling for every installation token. The broker requests their
        intersection with what the installation holds (GitHub refuses a
        request for more), so granting the App more on GitHub
        (administration, secrets, environments, ...) does not reach tokens
        minted here, and granting it less does not break minting.
      '';
    };
    allowedOwners = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        GitHub account logins (case-insensitive) whose installations of the
        App the broker serves. An installation on any other account is
        refused before the key signs for it.
      '';
    };
    apiUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://api.github.com";
      description = "GitHub REST API base the broker calls; tests point it at a fake.";
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      assertions = [
        {
          assertion = enabled;
          message = ''
            github-app-broker: secrets/github-app-key.age does not exist. It holds
            the GitHub App private key, encrypted to the host key ONLY (never with
            add-secret: agenix-rekey encrypts to jonathan's user key). On tuxedo,
            from a nixos-config worktree root, with a freshly generated App key:
              nix shell nixpkgs#age -c age -R /etc/ssh/ssh_host_ed25519_key.pub \
                -o secrets/github-app-key.age < /path/to/new-app-key.pem
            then commit it on the branch; the build goes green with it.
            Migration is not done until, after the deploy, the OLD App key is
            deleted in the App's settings on GitHub: agents could read it, and
            it stays valid until revoked. Then delete ~/.config/github-app/app.pem.
          '';
        }
        {
          assertion = cfg.allowedOwners != [ ]
            && lib.all (o: builtins.match "[A-Za-z0-9][A-Za-z0-9-]{0,38}" o != null) cfg.allowedOwners;
          message = "services.githubAppBroker.allowedOwners must list the GitHub logins whose App installations agents may use.";
        }
        {
          assertion = cfg.appId != null;
          message = "services.githubAppBroker.appId must be set to the GitHub App's id (App settings page, \"App ID\").";
        }
      ];

      users.users.github-app = {
        isSystemUser = true;
        group = "github-app";
        description = "Holder of the GitHub App private key";
      };
      users.groups.github-app = { };
      users.groups.github-app-clients.members = cfg.clients;
    }

    (lib.mkIf enabled {
      age.secrets.github-app-key = {
        file = cfg.keyCiphertext;
        owner = "github-app";
        group = "github-app";
        mode = "0400";
      };

      systemd.sockets.github-app-token = brokerSocket {
        description = "GitHub App installation-token broker";
        path = sockets.token;
      };
      systemd.services."github-app-token@" = sessionService {
        description = "Mint one GitHub App installation token";
        execStart = "${programs.mintToken}/bin/github-app-mint-token ${keyPath}";
        extra = {
          RuntimeMaxSec = 60;
          MemoryMax = "128M";
        };
      };

      systemd.sockets.github-app-mcp = brokerSocket {
        description = "GitHub MCP server, authenticated as the GitHub App";
        path = sockets.mcp;
      };
      systemd.services."github-app-mcp@" = sessionService {
        description = "GitHub MCP server session (GitHub App)";
        execStart = "${programs.mcpSession}/bin/github-app-mcp-session ${keyPath}";
      };
    })
  ]);
}
