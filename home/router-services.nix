{ pkgs, ... }:
# User services ported from ~/.config/systemd/user/.
# - Router services: originals under ~/.local/share/router-agent (uv-managed venv).
{
  # Router services: ExecStart was hardcoded to /home/jonathan/.local/bin/uv,
  # which existed on the prior Mint host (pip-installed) but not on NixOS.
  # nixpkgs provides uv at ${pkgs.uv}/bin/uv (resolved at activation time).
  # ConditionPathExists guards against the project dir not being present —
  # the router-agent project (uv-managed venv at %h/.local/share/router-agent)
  # is jonathan's personal repo, not part of the flake closure, so it may be
  # absent on fresh installs or rollbacks. Without the guard, systemd
  # auto-restart floods journal with CHDIR failures.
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
      # The watcher answers SIGTERM in under a second when idle (6 of 7 stops
      # on 2026-10-02), but once, stopped minutes after a restart with a
      # backlog, it sat in stop-sigterm for the full default 90 s and was
      # SIGKILLed. offline-ai stops this unit synchronously when it loads
      # the model, so that wait is the operator's. Its graceful teardown
      # joins its threads for at most 5 s each; 20 s is generous for that
      # and short for a wedge. The wedge itself belongs to router-agent.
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
      # No Persistent on a monotonic timer — see gh-token in
      # claude-services.nix: with a prior-boot stamp and an elapsed
      # OnBootSec it leaves the timer with no next elapse.
      Unit = "router-ingestor-scan.service";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
