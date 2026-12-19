# Claude Code's policy is the reviewed claude-config settings.json, installed
# as a MANAGED settings drop-in: root-owned, under /etc, and ranked above every
# user, project and local settings file. ~/.claude/settings.json is a read-only
# symlink into the deploy clone (claude-runtime-mounts.nix), but the agents'
# account owns ~/.claude and could swap that link; this drop-in is what makes
# a swapped link, settings.local.json or a repo's .claude/settings*.json carry
# no authority.
#
# The floor below is pinned in the store, so a claude-config PR cannot lift it:
# the served file is refused if it sets either key, since Claude Code does not
# document which drop-in wins a key both set. Nested objects may not merge
# either, so nothing under `sandbox` belongs here.
#   allowManagedPermissionRulesOnly  allow/ask/deny from other files are ignored
#   allowManagedHooksOnly            only managed hooks and managed-enabled
#                                    plugins' hooks run (disables /goal)
# The floor goes in only after the policy it guards: with the floor and no
# 60-claude-config.json, every session would run with no hooks and no rules.
# Before the first good projection the user settings file still governs.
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
  floorFile = pkgs.writeText "claude-code-managed-floor.json" (builtins.toJSON floor);

  # 50-mcp.json's keys are pinned in Nix too, and 60 may sort after it.
  # disableClaudeAiConnectors is left out: true in any scope wins, and the
  # served file sets it.
  mcpKeys = lib.optionals (config.claude.mcp.enable or false)
    (lib.remove "disableClaudeAiConnectors"
      (lib.attrNames (builtins.fromJSON
        (builtins.unsafeDiscardStringContext config.claude.mcp.policyJSON))));
  reserved = lib.attrNames floor ++ mcpKeys;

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

  systemd.tmpfiles.rules = [ "d ${dropins} 0755 root root -" ];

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
      # In order, stopping at the first failure.
      ExecStart = [
        (lib.escapeShellArgs ([
          "${project}/bin/claude-settings-project"
          "--served" served
          "--live" live
        ] ++ lib.concatMap (k: [ "--reserved" k ]) reserved))
        (lib.escapeShellArgs [
          "${project}/bin/claude-settings-project"
          "--served" floorFile
          "--live" "${dropins}/10-floor.json"
        ])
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
