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

  failuresDir = "/var/lib/unit-failures";
  record = "${failuresDir}/claude-mcp-import.json";

  import' = pkgs.runCommand "claude-mcp-import" {
    nativeBuildInputs = [ pkgs.python3 ];
  } (import ../../lib/script.nix ./claude-mcp-import.sh {
    claude_mcp_import_py = ../../scripts/claude-mcp-import.py;
    python3 = pkgs.python3;
    test_import_py = ../../tests/claude-mcp-import/test_import.py;
  });

  failureNotify = pkgs.writeShellApplication {
    name = "claude-mcp-import-failure-notify";
    runtimeInputs = [ pkgs.jq pkgs.coreutils ];
    text = import ../../lib/script.nix ./claude-mcp-import-failure-notify.sh {
      live = live;
      failuresDir = failuresDir;
      record = record;
    };
  };

  clearRecord = pkgs.writeShellScript "claude-mcp-import-clear" (import ../../lib/script.nix ./claude-mcp-import-clear.sh {
    coreutils = pkgs.coreutils;
    record = record;
  });
in
{
  systemd.services.claude-mcp-import = {
    description = "Mirror the managed mcp-servers.json into ~/.claude.json";
    after = [ "claude-runtime-deploy.service" ];
    wantedBy = lib.optional hasList "multi-user.target";
    restartTriggers = lib.optional hasList config.environment.etc."claude-code/mcp-servers.json".source;
    unitConfig = {
      OnFailure = "claude-mcp-import-failure-notify.service";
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
      ExecStopPost = "+${clearRecord}";
      Nice = 10;
      TimeoutStartSec = 90;
      NoNewPrivileges = true;
      PrivateNetwork = true;
      PrivateTmp = true;
      ProtectSystem = "full";
    };
  };

  systemd.services.claude-runtime-deploy.unitConfig.OnSuccess = [ "claude-mcp-import.service" ];

  systemd.services.claude-mcp-import-failure-notify = {
    description = "Record a failed claude-mcp-import run for the SessionStart report";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe failureNotify;
    };
  };
}
