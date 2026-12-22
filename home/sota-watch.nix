{ pkgs, ... }:
# SOTA-watch daily runner, ~/Repos/sota-watch/runner/run-watch.sh. Activation
# does not clone that repo, so without the checkout the wrapper logs
# "skipping" and exits 0.
#
# sota-watch-refresh-roster rebuilds the AI power-users roster from a public
# Google Sheet's CSV export before the research run, writing only on change.
# Its output is git-ignored: the public repo holds the tool, not the data.
# Both units record failures through lib/unit-failure.nix, since nobody
# watches a daily oneshot's journal.
let
  unitFailure = import ../lib/unit-failure.nix { inherit pkgs; };
  failureRecord = unitFailure.user {
    summary = "SOTA-watch failed. Likely: Claude usage limit, invalid /run/agenix/claude-token (regenerate: claude setup-token), research-agent MCP down, or sheet fetch failure. Logs: ~/.local/share/sota-watch/run.log, refresh-roster.log.";
    quietOffline = true;
  };

  # Single-generation log rotation at 5 MiB, embedded in both wrappers as a
  # shell fragment.
  rotateFragment = logPath: ''
    if [ -f "${logPath}" ] && [ "$(${pkgs.coreutils}/bin/stat -c %s "${logPath}")" -gt 5242880 ]; then
      mv "${logPath}" "${logPath}.1"
    fi
  '';

  runnerScript = pkgs.writeShellScript "sota-watch-run" (import ../lib/script.nix ./sota-watch-run.sh {
    rotateFragment = rotateFragment "$RUNLOG";
  });

  refreshRosterScript = pkgs.writeShellScript "sota-watch-refresh-roster" (import ../lib/script.nix ./sota-watch-refresh-roster.sh {
    rotateFragment = rotateFragment "$RUNLOG";
  });
in
{
  # notify-send on the user PATH: the runner's Claude allowlist grants
  # `Bash(notify-send*)` for medium and high findings, which exit 127 without
  # it. tests/base.nix asserts it.
  home.packages = [ pkgs.libnotify ];

  systemd.user.services.sota-watch = {
    Unit.Description = "SOTA-watch daily runner";
    Service = {
      Type = "oneshot";
      ExecStart = "${runnerScript}";
      ExecStopPost = [ failureRecord ];
    };
  };

  systemd.user.timers.sota-watch = {
    Unit.Description = "SOTA-watch daily runner — 07:37 local";
    Timer = {
      OnCalendar = "*-*-* 07:37:00";
      Persistent = true;
      RandomizedDelaySec = "10m";
    };
    Install.WantedBy = [ "timers.target" ];
  };

  systemd.user.services.sota-watch-refresh-roster = {
    Unit.Description = "SOTA-watch AI power-users roster refresh from source sheet";
    Service = {
      Type = "oneshot";
      ExecStart = "${refreshRosterScript}";
      ExecStopPost = [ failureRecord ];
    };
  };

  # Before sota-watch, so the research run sees the latest roster. Same jitter
  # and Persistent catch-up as the research timer.
  systemd.user.timers.sota-watch-refresh-roster = {
    Unit.Description = "SOTA-watch roster refresh — 06:47 local";
    Timer = {
      OnCalendar = "*-*-* 06:47:00";
      Persistent = true;
      RandomizedDelaySec = "10m";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
