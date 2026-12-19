# Claude Code's policy is the reviewed claude-config settings.json, installed
# as a MANAGED settings drop-in: root-owned, under /etc, and ranked above every
# user, project and local settings file. ~/.claude/settings.json is a read-only
# symlink into the deploy clone (claude-runtime-mounts.nix), but the agents'
# account owns ~/.claude and could swap that link; this drop-in is what makes
# a swapped link, settings.local.json or a repo's .claude/settings*.json carry
# no authority.
#
# The floor below is pinned in the store, so a claude-config PR cannot lift it.
# It holds only top-level keys runtime/settings.json never sets: Claude Code
# does not document which drop-in wins a key both set, nor whether nested
# objects merge, so nothing under `sandbox` belongs here.
#   allowManagedPermissionRulesOnly  allow/ask/deny from other files are ignored
#   allowManagedHooksOnly            only managed hooks and managed-enabled
#                                    plugins' hooks run (disables /goal)
#
# Triggered by claude-runtime-deploy.service succeeding, not by a path unit on
# the served file: git unlinks and recreates, so a watch fires on a file that
# is momentarily absent or half-written.
{ config, lib, pkgs, ... }:
let
  served = "/var/lib/claude-runtime/checkout/runtime/settings.json";
  dropins = "/etc/claude-code/managed-settings.d";
  live = "${dropins}/60-claude-config.json";

  floor = {
    allowManagedPermissionRulesOnly = true;
    allowManagedHooksOnly = true;
  };

  unitFailure = import ../../lib/unit-failure.nix { inherit pkgs; };

  # The suite runs against the installed file, so the store path the unit
  # executes is the one that passed it, and a red suite fails the host build.
  project = pkgs.runCommand "claude-settings-project" {
    nativeBuildInputs = [ pkgs.python3 pkgs.jq ];
  } (import ../../lib/script.nix ./claude-settings-project.sh {
    claude_settings_project_py = ../../scripts/claude-settings-project.py;
    python3 = pkgs.python3;
    test_project_py = ../../tests/claude-settings-sync/test_project.py;
  });
in
{
  imports = [ ./unit-failures.nix ];

  environment.etc."claude-code/managed-settings.d/10-floor.json" = {
    text = builtins.toJSON floor;
    mode = "0644";
  };

  systemd.services.claude-settings-sync = {
    description = "Install the served claude-config settings.json as Claude Code managed policy";
    after = [ "claude-runtime-deploy.service" ];
    unitConfig = {
      # Started once per deploy tick; a start limit would turn a burst of
      # ticks into a unit that silently stops running.
      StartLimitIntervalSec = 0;
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.escapeShellArgs [
        "${project}/bin/claude-settings-project"
        "--served" served
        "--live" live
      ];
      ExecStopPost = [
        (unitFailure.system {
          summary = "Merged claude-config settings.json changes are not reaching Claude Code's managed policy; ${live} was left unchanged.";
          inspect = "journalctl -u claude-settings-sync.service -n 50";
        })
      ];
      UMask = "0022";
      Nice = 10;
      TimeoutStartSec = 60;
      NoNewPrivileges = true;
      PrivateNetwork = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ReadWritePaths = [ dropins ];
    };
  };

  systemd.services.claude-runtime-deploy.unitConfig.OnSuccess = [ "claude-settings-sync.service" ];
}
