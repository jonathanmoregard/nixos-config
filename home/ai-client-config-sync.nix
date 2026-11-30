{ lib, pkgs, ... }:
let
  networkOnline = import ./network-online-script.nix { inherit pkgs; };
  ghHost = import ./gh-host-token.nix { inherit pkgs; };
  credentialHelper = "${ghHost.credentialHelper}/bin/gh-app-credential";

  renderInNamespace = pkgs.writeShellScript "ai-client-config-render-isolated" (import ../lib/script.nix ./ai-client-config-render-isolated.sh {
    util_linux = pkgs.util-linux;
    python3 = pkgs.python3;
  });

  syncScript = pkgs.writeShellApplication {
    name = "ai-client-config-codex-sync";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.git
      pkgs.python3
      pkgs.rsync
      pkgs.util-linux
    ];
    text = import ../lib/script.nix ./ai-client-config-codex-sync.sh {
      credentialHelper = credentialHelper;
      jq = lib.getExe pkgs.jq;
      renderInNamespace = renderInNamespace;
    };
  };

  failureNotify = pkgs.writeShellApplication {
    name = "ai-client-config-codex-sync-failure-notify";
    runtimeInputs = [ pkgs.libnotify networkOnline ];
    text = builtins.readFile ./ai-client-config-codex-sync-failure-notify.sh;
  };
in
{
  # systemd's bind paths require targets to exist before its mount
  # namespace is created. Make renderer-owned roots available on fresh hosts.
  home.activation.ensureAiClientConfigSyncDirs =
    lib.hm.dag.entryAfter [ "writeBoundary" ] (builtins.readFile ./activation-ensure-ai-client-config-sync-dirs.sh);

  home.packages = [ syncScript ];

  systemd.user.services.ai-client-config-codex-sync = {
    Unit = {
      Description = "Render latest Claude config into Codex";
      After = [ "default.target" ];
      OnFailure = [ "ai-client-config-codex-sync-failure-notify.service" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${syncScript}/bin/ai-client-config-codex-sync";
      Environment = "PYTHONDONTWRITEBYTECODE=1";
      Nice = 10;
      IOSchedulingClass = "idle";
      TimeoutStartSec = "15min";
      RuntimeDirectory = "ai-client-config-sync";
      RuntimeDirectoryMode = "0700";

      NoNewPrivileges = "yes";
      PrivateTmp = "yes";
      ProtectSystem = "strict";
      ProtectHome = "tmpfs";
      # GitHub credentials: only the App host-token directory (a directory,
      # not the file, so the timer's atomic rename stays visible). No gh
      # config and no user bus: the founder's keyring is out of reach.
      # Trusted wrapper snapshots explicit Claude config entry points and
      # enabled plugin roots. renderInNamespace masks the live home and runtime
      # directory, then exposes only the sparse source snapshot read-only.
      BindReadOnlyPaths = lib.concatStringsSep " " [
        "-%h/.claude"
        "-%h/.claude.json"
        "-%h/.cache/gh-tokens/host"
        "-%h/Repos"
      ];
      BindPaths = lib.concatStringsSep " " [
        "%h/.codex"
        "%h/.agents/plugins"
        "%h/plugins/claude-mirror"
        "%h/.local/state/ai-client-config-sync"
      ];
      InaccessiblePaths = lib.concatStringsSep " " [
        "-%h/.codex/auth.json"
        "-%h/.codex/sessions"
        "-%h/.codex/history.jsonl"
        "-%h/.codex/session_index.jsonl"
        "-%h/.codex/shell_snapshots"
        "-%h/.codex/tasks"
        "-%h/.codex/tmp"
        "-%h/.codex/.tmp"
        "-%h/.codex/cache"
        "-%h/.codex/log"
        "-%h/.codex/mcp-oauth-locks"
        "-%h/.codex/goals_1.sqlite"
        "-%h/.codex/goals_1.sqlite-shm"
        "-%h/.codex/goals_1.sqlite-wal"
        "-%h/.codex/logs_2.sqlite"
        "-%h/.codex/logs_2.sqlite-shm"
        "-%h/.codex/logs_2.sqlite-wal"
        "-%h/.codex/memories"
        "-%h/.codex/memories_1.sqlite"
        "-%h/.codex/memories_1.sqlite-shm"
        "-%h/.codex/memories_1.sqlite-wal"
        "-%h/.codex/state_5.sqlite"
        "-%h/.codex/state_5.sqlite-shm"
        "-%h/.codex/state_5.sqlite-wal"
      ];
      ProtectKernelTunables = "yes";
      ProtectKernelModules = "yes";
      ProtectControlGroups = "yes";
      RestrictSUIDSGID = "yes";
      LockPersonality = "yes";
      MemoryMax = "1G";
      TasksMax = 256;
    };
  };

  systemd.user.services.ai-client-config-codex-sync-failure-notify = {
    Unit.Description = "Report Claude to Codex sync failure";
    Service = {
      Type = "oneshot";
      ExecStart = "${failureNotify}/bin/ai-client-config-codex-sync-failure-notify";
    };
  };

  systemd.user.timers.ai-client-config-codex-sync = {
    Unit.Description = "Refresh Codex from latest Claude config hourly";
    Timer = {
      OnBootSec = "5min";
      OnCalendar = "hourly";
      Persistent = true;
      AccuracySec = "5min";
      RandomizedDelaySec = "5min";
      Unit = "ai-client-config-codex-sync.service";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
