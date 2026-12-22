{ pkgs, ... }:
# ai-router, home-manager side. The router itself (CLI, launcher, hooks,
# ranking-evidence updater) lives in the ~/.claude repo; this module puts
# ~/.claude/bin on PATH and runs the updater daily.
#
# The updater is missing on some hosts (fresh install, test VM), so a missing
# script logs a skip and exits 0. Failures reach Claude, not only the desktop,
# through three channels: ~/.local/state/ai-router/ranking.last-run.json,
# written before the run (finished_at null, which also marks a killed run) and
# after it, for a SessionStart hook to read; the shared failure record
# (lib/unit-failure.nix); and a best-effort critical notification.
let
  # Rolls the log to .1 past 5 MiB; the runner only ever appends.
  rotateFragment = logPath: ''
    if [ -f "${logPath}" ] && [ "$(stat -c %s "${logPath}")" -gt 5242880 ]; then
      mv -f -- "${logPath}" "${logPath}.1"
    fi
  '';

  rankingRunner = pkgs.writeShellApplication {
    name = "ai-router-ranking-run";
    runtimeInputs = [ pkgs.coreutils ];
    text = import ../lib/script.nix ./ai-router-ranking-run.sh {
      rotateFragment = rotateFragment "$RUNLOG";
      python3 = pkgs.python3;
    };
  };

  unitFailure = import ../lib/unit-failure.nix { inherit pkgs; };
in
{
  # Repo-managed launchers. Rendered into hm-session-vars.sh, which the
  # HM zsh module sources from .zshenv, so login and interactive shells
  # both see it (tests/base.nix asserts on a login shell's $PATH).
  home.sessionPath = [ "$HOME/.claude/bin" ];

  systemd.user.services.ai-router-ranking = {
    Unit.Description = "ai-router ranking-evidence updater";
    Service = {
      Type = "oneshot";
      ExecStart = "${rankingRunner}/bin/ai-router-ranking-run";
      # The updater runs out of the ~/.claude git checkout; bytecode
      # caches there would dirty a tree that is meant to stay clean.
      Environment = "PYTHONDONTWRITEBYTECODE=1";
      Nice = 10;
      IOSchedulingClass = "idle";
      # The updater bounds each fetch itself (--timeout-s); this is the
      # backstop for a hang elsewhere. A kill leaves finished_at null in the
      # outcome file.
      TimeoutStartSec = "15min";
      ExecStopPost = [
        (unitFailure.user {
          summary = "ai-router ranking updater failed. Log: ~/.local/share/ai-router/ranking.log; outcome: ~/.local/state/ai-router/ranking.last-run.json.";
        })
      ];
    };
  };

  systemd.user.timers.ai-router-ranking = {
    Unit.Description = "ai-router ranking-evidence updater — 08:17 local";
    Timer = {
      OnCalendar = "*-*-* 08:17:00";
      Persistent = true;
      RandomizedDelaySec = "10m";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
