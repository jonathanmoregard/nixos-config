{ pkgs, ... }:
# session-reflect backfill: the Friday drain of SessionEnd reflections a spend
# cap dropped. The drain, ~/.claude's skills/session-reflect/backfill.sh, owns
# every budget gate; this module offers it an hourly tick on Fridays and the
# failure record (lib/unit-failure.nix, detail in
# ~/.claude/reflections/backfill/last-run.json). The toast is suppressed
# offline, where an unreadable quota closes the gate on every tick.
#
# PATH puts ~/.local/bin (claude) and ~/.claude/bin (ai-router) ahead of the
# store tools; the drain passes it on to the workers it spawns.
let
  runner = pkgs.writeShellApplication {
    name = "session-reflect-backfill-run";
    runtimeInputs = with pkgs; [
      bash coreutils findutils gnugrep gawk jq util-linux python3 systemd
    ];
    text = builtins.readFile ./session-reflect-backfill-run.sh;
  };

  unitFailure = import ../lib/unit-failure.nix { inherit pkgs; };
in
{
  systemd.user.services.session-reflect-backfill = {
    Unit.Description = "Drain quota-dropped session reflections (Fridays, budget-gated)";
    Service = {
      Type = "oneshot";
      ExecStart = "${runner}/bin/session-reflect-backfill-run";
      # Background maintenance: the script also paces itself on load and
      # memory; these keep its own processes behind interactive work.
      Nice = 19;
      IOSchedulingClass = "idle";
      # Backstop for a hang: the kill fails the unit, which writes the record.
      TimeoutStartSec = "3h";
      ExecStopPost = [
        (unitFailure.user {
          summary = "Reflection backfill drain failed. Log: ~/.local/share/session-reflect/backfill.log; outcome: ~/.claude/reflections/backfill/last-run.json.";
          quietOffline = true;
        })
      ];
    };
  };

  systemd.user.timers.session-reflect-backfill = {
    Unit.Description = "session-reflect backfill drain — hourly on Fridays";
    Timer = {
      OnCalendar = "Fri *-*-* *:07:00";
      RandomizedDelaySec = "5m";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
