{ pkgs, ... }:
# User services for router-agent (uv-managed venv under
# ~/.local/share/router-agent).
{
  # ConditionPathExists: the router-agent project is a personal repo outside
  # the flake closure and may be absent; without the guard systemd's
  # auto-restart floods the journal with CHDIR failures.
  systemd.user.services.router-ingestor = {
    Unit = {
      Description = "Router personal-assistant ingestor (inlet -> inbox)";
      After = [ "default.target" ];
      ConditionPathExists = "%h/.local/share/router-agent";
    };
    Service = {
      Type = "simple";
      WorkingDirectory = "%h/.local/share/router-agent";
      ExecStart = "${pkgs.uv}/bin/uv run router-ingestor --paths %h/.config/router/paths.yaml watch";
      Restart = "on-failure";
      RestartSec = 5;
      # The watcher usually stops on SIGTERM within a second but can wedge in
      # stop-sigterm. offline-ai stops this unit synchronously when it loads
      # the model, so that wait is the operator's. Graceful teardown joins its
      # threads for at most 5 s each; 20 s covers that.
      TimeoutStopSec = 20;
    };
    Install.WantedBy = [ "default.target" ];
  };

  systemd.user.services.router-worker = {
    Unit = {
      Description = "Router worker (inbox -> HITL queue)";
      After = [ "router-ingestor.service" ];
      ConditionPathExists = "%h/.local/share/router-agent";
    };
    Service = {
      Type = "simple";
      WorkingDirectory = "%h/.local/share/router-agent";
      ExecStart = "${pkgs.uv}/bin/uv run router-worker --paths %h/.config/router/paths.yaml watch";
      Restart = "on-failure";
      RestartSec = 10;
    };
    Install.WantedBy = [ "default.target" ];
  };

  systemd.user.services.router-ingestor-scan = {
    Unit = {
      Description = "Router ingestor hourly safety-net scan (scan-once)";
      ConditionPathExists = "%h/.local/share/router-agent";
    };
    Service = {
      Type = "oneshot";
      WorkingDirectory = "%h/.local/share/router-agent";
      ExecStart = "/bin/sh -c '${pkgs.uv}/bin/uv run router-ingestor --paths %h/.config/router/paths.yaml scan-once >> %h/.local/state/router/audit/ingestor-cron.log 2>&1'";
    };
  };

  systemd.user.timers.router-ingestor-scan = {
    Unit.Description = "Hourly trigger for router-ingestor-scan.service";
    Timer = {
      OnBootSec = "5min";
      OnUnitActiveSec = "1h";
      # No Persistent on a monotonic timer (see gh-token in
      # claude-services.nix): with a prior-boot stamp and an elapsed OnBootSec
      # the timer has no next elapse.
      Unit = "router-ingestor-scan.service";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
