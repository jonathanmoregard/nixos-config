{ pkgs, ... }:
# session-reflect backfill — the Friday drain of quota-dropped reflections.
#
# The drain itself lives in the ~/.claude repo
# (skills/session-reflect/backfill.sh); this module only provides the
# schedule and the failure path, same split as home/ai-router.nix.
#
# Policy (Jonathan, 2026-10-02): on Fridays, before the weekly reset, if the
# weekly and monthly budgets are still ample, work through the backlog of
# SessionEnd reflections a spend cap dropped. The script owns every gate
# (Friday, weekly reset ahead, weekly > 20% left, monthly spend below the
# week-of-month threshold) and re-checks them per item; the timer only
# offers it a chance every hour on Fridays. A tick on a closed gate costs one
# quota read and exits 0.
#
# Guard path: the script is absent on a fresh host, in the test VM, and on
# dellan until the ~/.claude PR merges — log "skipping", exit 0.
#
# Failure reaches Claude (2026-08-31 constraint): the script writes
# ~/.claude/reflections/backfill/last-run.json and exits non-zero on a crash
# or a fail-closed gate; a hung run is killed by TimeoutStartSec. Either way
# the shared failure record (lib/unit-failure.nix) speaks, its summary naming
# last-run.json for the detail. The toast is suppressed offline: an
# unreadable quota fails the gate closed, and an offline Friday would
# otherwise raise a critical toast on every hourly tick.
#
# PATH: the drain shells out to `claude` (~/.local/bin) and `ai-router`
# (~/.claude/bin) and hands PATH on to the reflection workers it spawns via
# `systemd-run --user`, so both user dirs go in front of the store tools.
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
