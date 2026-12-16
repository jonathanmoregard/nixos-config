# Makes the mcpServers of ~/.claude.json exactly the list in
# /etc/claude-code/mcp-servers.json, the one the managed policy enforces — see
# scripts/claude-mcp-import.py. The list changes on rebuild, so a rebuild reruns it.
{ config, lib, pkgs, ... }:
let
  user = "jonathan";
  group = "users";
  home = "/home/${user}";

  served = "/etc/claude-code/mcp-servers.json";
  live = "${home}/.claude.json";
  marker = "${home}/.claude/.projection-enabled";

  hasList = config.environment.etc ? "claude-code/mcp-servers.json";

  unitFailure = import ../../lib/unit-failure.nix { inherit pkgs; };

  import' = pkgs.runCommand "claude-mcp-import" {
    nativeBuildInputs = [ pkgs.python3 ];
  } (import ../../lib/script.nix ./claude-mcp-import.sh {
    claude_mcp_import_py = ../../scripts/claude-mcp-import.py;
    python3 = pkgs.python3;
    test_import_py = ../../tests/claude-mcp-import/test_import.py;
  });
in
{
  imports = [ ./unit-failures.nix ];

  systemd.services.claude-mcp-import = {
    description = "Mirror the managed mcp-servers.json into ~/.claude.json";
    after = [ "claude-runtime-deploy.service" ];
    wantedBy = lib.optional hasList "multi-user.target";
    restartTriggers = lib.optional hasList config.environment.etc."claude-code/mcp-servers.json".source;
    unitConfig = {
      StartLimitIntervalSec = 0;
    };
    serviceConfig = {
      Type = "oneshot";
      User = user;
      Group = group;
      ExecStart = lib.escapeShellArgs [
        "${import'}/bin/claude-mcp-import"
        "--served" served
        "--live" live
        "--marker" marker
      ];
      ExecStopPost = [
        (unitFailure.system {
          summary = "Managed mcp-servers.json changes are not reaching ~/.claude.json; the live MCP server list is stale.";
          inspect = "journalctl -u claude-mcp-import.service -n 50";
        })
      ];
      Nice = 10;
      TimeoutStartSec = 90;
      NoNewPrivileges = true;
      PrivateNetwork = true;
      PrivateTmp = true;
      ProtectSystem = "full";
    };
  };

  systemd.services.claude-runtime-deploy.unitConfig.OnSuccess = [ "claude-mcp-import.service" ];
}
