# Aggregator schema-skew detector — the check that would have caught a
# three-day, completely silent outage of the memory index.
#
# ── The incident ──
#
# Three components share one SQLite cache and each knows only its own half of
# the contract:
#
#   * the READER — `aggregator-mcp`, launched by Claude Code; out of the live
#     working tree at the time of the incident, out of the per-user profile
#     (i.e. `pkgs.aggregator`) since 2026-08-31 — opens the cache read-only
#     and refuses every call when `PRAGMA user_version != SCHEMA_VERSION`. It
#     can NEVER migrate: read-only by construction.
#   * the WRITER — `pkgs.aggregator`, what aggregator-ingest.service execs and
#     what `aggregator` on $PATH resolves to — is a uv2nix build of the rev
#     pinned as the `aggregator-src` flake input. It runs `migrate()`, which
#     ENDS by stamping `PRAGMA user_version` with its OWN constant.
#   * the CACHE carries whatever the writer last stamped.
#
# On 2026-08-27 SCHEMA_VERSION went 5 -> 6 upstream. The reader picked it up
# immediately, because it runs from the tree. The pin did not move, so the
# writer stayed at 5, re-stamped `user_version = 5` every thirty minutes, and
# EXITED 0 EVERY TIME. Recall was 100% dead for three days.
#
# ── Why nothing already here caught it, and why this is a new unit ──
#
# aggregator-ingest-timer.nix has two failure channels and this incident
# defeats BOTH, which is the whole reason a third thing has to exist:
#
#   1. The ingest unit's failure record fires when the UNIT fails. The unit did not fail. It succeeded, on time, ~every 30
#      minutes, for three days, while destroying the thing it was maintaining.
#      A failure record cannot see a successful run and never will.
#   2. `AGGREGATOR_NOTIFY_COMMAND`, the aggregator's own in-process notifier,
#      fires on a run that exits 0 but has something to say. This run had
#      nothing to say — by its own lights it ingested 797 new observations
#      into a healthy cache at exactly the schema version it expected.
#
# Both channels report on the RUN. The failure is not in the run; it is in the
# relationship between the run's build and a different build somewhere else on
# the disk. No component holds more than two of the three version numbers, and
# every pair looks healthy from inside — the writer sees cache 5 and itself 5
# and cannot know 6 exists, because the code that would notice was compiled
# from the same stale rev.
#
# So this unit is a fourth thing that holds all three at once. It is also why
# the detector must NOT live inside the ingest run: a detector built from the
# stale pin is blind to exactly the class of skew it is meant to find.
#
# ── Why it does not, and must not, run `aggregator` ──
#
# The aggregator CLI calls `store.migrate()` on every subcommand except
# `embed`, and `migrate()` writes `PRAGMA user_version`. So `aggregator status`
# — the obvious probe, and the command the MCP's own remediation string still
# recommends — is a WRITE that re-stamps the cache at the prober's version.
# Probing with it from the schema-5 build performs the exact damage it is being
# asked to report on and destroys the evidence in the same breath.
#
# The probe therefore opens the cache read-only and reads two source files as
# text. It runs NO subprocesses at all, which also means a writer too broken or
# too wedged to execute is still measurable and cannot hang this unit.
#
# ── Where the probe comes from: the packaged `aggregator-schema-probe` ──
#
# `${pkgs.aggregator}/bin/aggregator-schema-probe`, the console script the
# aggregator installs beside `aggregator` and `aggregator-mcp` (declared in its
# pyproject.toml; overlays/aggregator.nix wraps all three). Until 2026-09-05
# this unit ran `python3 $HOME/Repos/aggregator/aggregator/health/schema_probe.py`
# — the developer checkout — on the argument that the probe had to be exactly
# as current as the reader, which then ran out of that same checkout. Two
# things changed underneath that argument:
#
#   * the READER moved. Since 2026-08-31 ~/.claude.json launches
#     `/etc/profiles/per-user/<user>/bin/aggregator-mcp` — this very package —
#     so reader, writer and probe are ONE derivation built from ONE rev, and
#     "as current as the reader" holds by construction instead of by reaching
#     into a checkout.
#   * on 2026-09-05 the checkout-resident probe raised a FALSE "recall is
#     dead" toast: ~/Repos/aggregator had been pulled past a schema bump while
#     reader, writer and cache were all still one version behind it, and the
#     probe reported the checkout's number as the reader's. A probe read out
#     of a working tree measures whichever branch happens to be checked out —
#     the exact defect the 2026-08-16 packaging change closed for the ingest
#     timer.
#
# The old objection to "taking it from the writer's pin" — a predicate shipped
# from a stale input goes stale with it — does not bite THIS probe, and that is
# the property that makes the packaged form safe: the probe never imports its
# own SCHEMA_VERSION. It reads the reader's constant as text out of the tree
# that ~/.claude.json's `command` resolves to (walking the Nix wrapper chain),
# reads the writer's the same way out of AGGREGATOR_WRITER_BIN, and reads the
# cache's stamp read-only. Every number comes from a subject, none from the
# prober; with no aggregator entry in ~/.claude.json at all it falls back to
# its own tree and says so in `reader_dir`. A probe older than the config
# shape it meets reports UNKNOWN — loud, never "fine" — which is the rule this
# unit already lives by.
#
# Still rejected: vendoring the predicate here as shell. Then nixos-config and
# the aggregator each own a copy of "what counts as healthy", and a detector
# that disagrees with itself about whether the machine is sick is worse than
# either half alone.
#
# AGGREGATOR_SCHEMA_PROBE stays as an escape hatch. It names an EXECUTABLE
# (exec'd directly, not fed to an interpreter); tests/base.nix drives the
# script's verdict routing through it with stub executables.
#
# ── How the WRITER is named, and why it is NOT looked up on PATH ──
#
# Measured on dellan 2026-08-31 09:50, this unit had NEVER been able to pass,
# on any run, on any machine state:
#
#   aggregator schema health: aggregator recall health UNVERIFIED
#   the aggregator WRITER's schema version could not be determined (looked at
#   no `aggregator` on PATH).
#
# A systemd unit starts from a near-empty environment. This unit's PATH is the
# NixOS default for user units — coreutils, findutils, gnugrep, gnused,
# systemd — and no `aggregator` has ever been on it. The probe falls back to a
# PATH search when it is not told which writer to look at, that search found
# nothing every single time, and the whole check therefore reported UNVERIFIED
# by construction. A detector that is structurally incapable of a healthy
# verdict is worse than no detector: it occupies the slot.
#
# So the writer is NAMED, as `${pkgs.aggregator}/bin/aggregator`, via the
# probe's own AGGREGATOR_WRITER_BIN override. Three candidates were weighed:
#
#   * `/etc/profiles/per-user/jonathan/bin/aggregator` hard-coded — spells a
#     username, so it is wrong for any other user and wrong on a fresh machine
#     until that user's profile has been populated at least once. It is also a
#     DIFFERENT FACT from the one that matters: the profile entry is what a
#     human types, not what stamps the cache.
#   * putting the profile directory on PATH — keeps the ambient dependency and
#     makes it worse, because it turns a deterministic answer into a search. With
#     two aggregators reachable the search order silently decides which one gets
#     called "the writer", and a detector that reports a WRONG number is strictly
#     worse than one that reports a missing one.
#   * naming the derivation — chosen. `aggregator-ingest-timer.nix` execs
#     `lib.getExe pkgs.aggregator`; this is the same expression, so the probe
#     measures the writer that actually stamps the cache BY CONSTRUCTION rather
#     than by coincidence. Being in this unit's own closure, it cannot be missing
#     while the unit exists — the same argument the ingest timer makes when it
#     drops its checkout guard — which holds on a fresh machine and across every
#     rebuild, with no activation ordering to get right.
#
# THIS IS NOT the "take it from ${aggregator-src}" alternative rejected above,
# though it looks identical at a glance. That rejection is about where the
# PROBE — the predicate, the thing that decides — comes from; a predicate
# shipped from the writer's pin goes stale with the writer and is blind to
# exactly this class of skew. What is taken from the pin here is the SUBJECT
# being measured, and the subject must be the pin: measuring anything else
# measures a writer that is not the one stamping the cache.
#
# ── Exit semantics: UNVERIFIED is a FAILURE, not a success ──
#
# The same 2026-08-31 run recorded `ExecMainStatus=0`, `Result=success`. Every
# probe verdict — writer behind, cache dead, could-not-measure — fell through
# to one `exit 0`. So `OnFailure=` never fired, systemd recorded three days of
# green, and paired with the 24h toast debounce a permanently broken detector
# was completely silent. That is the identical shape of the incident this unit
# was built to catch, reproduced inside the catcher.
#
# The probe's exit code is now the UNIT's exit code, passed through verbatim:
# 0 fine, 10 writer behind, 20 recall dead, 30 could not measure. Only a
# VERIFIED-healthy run exits 0, which is the "unknown schema => warn, never
# 'fine'" rule this system already follows, expressed where systemd can see it.
# Passing the code through rather than collapsing to `exit 1` also carries the
# verdict to the OnFailure unit in $MONITOR_EXIT_STATUS and to an operator in
# `systemctl show -p ExecMainStatus`, with no journal parsing — and it keeps 1
# and 2 free to mean "the detector itself is broken", which is the convention
# schema_probe.py's own exit-code table states.
#
# ── ...without becoming an hourly OnFailure siren ──
#
# The opposite failure is real: an hourly `notify-send -u critical` from
# OnFailure is a channel an operator mutes, and a muted channel is the silence
# we started from. Two things are deliberately NOT the same kind of signal:
#
#   * the unit's FAILED STATE is a level. It costs nothing to be permanent, it
#     is exactly the durable machine-readable signal that was missing, and it
#     is not debounced.
#   * the TOAST is an edge, and it is what would spam. Before this change the
#     OnFailure notifier had no debounce at all, so simply exiting non-zero
#     would have made things worse, not better.
#
# So the notifier now suppresses on two grounds. First, it is verdict-aware:
# the health script stamps its own $INVOCATION_ID whenever it announces, and
# the notifier compares that against $MONITOR_INVOCATION_ID (systemd sets it
# for OnFailure= units; verified on dellan — the two ids match exactly). If the
# check already spoke about this very run, the notifier journals one line and
# does NOT re-toast the same fault; its reason to exist is the case where the
# check was killed, timed out, or died before saying anything. Second, that
# remaining case carries its own 24h stamp, so even a detector that is down for
# a week toasts once a day. Both fail OPEN — an absent or unreadable marker
# toasts — because an undelivered warning is recoverable and a suppressed one
# is the whole incident.
#
# Net per standing fault: one toast per 24h, unchanged; plus a unit that stays
# `failed` and a journal line every tick, which are the channels that were
# missing. And the toast is not the only reader — a Claude session learns the
# same verdict from the SessionStart hook that runs this same probe, so a
# background failure reaches the agent that can fix it without a human relaying
# it.
#
# NOTHING BELOW MAY SPELL A PATH UNDER THE HOME DIRECTORY. tests/base.nix greps
# the generated script text for `/home/`, deliberately without parsing shell
# syntax, and asserts the ingest wrapper is free of it. This script resolves
# everything at runtime from $HOME and $XDG_STATE_HOME instead — which is the
# shape that ban's own rationale endorses ("the aggregator resolves those
# itself at runtime from $HOME").
#
# ── Notification: journal always, toast debounced, stamp cleared on recovery ──
#
# Modelled on `mkFailureNotify` in the aggregator repo's own home-manager
# module (nix/aggregator.nix): journal line first and unconditionally, then a
# best-effort `notify-send`, then a 24h debounce stamp armed ONLY after
# notify-send exits 0, failing open on both halves.
#
# Two deliberate departures:
#
#   * ITS OWN STAMP FILE. That module names a shared stamp as a bug and
#     reproduces it; two detectors sharing one stamp means whichever fires
#     first silences the other for a day. This one is `schema-skew-notified`
#     and is touched by nothing else.
#   * THE STAMP IS REMOVED ON RECOVERY. mkFailureNotify has no recovery path,
#     because OnFailure only ever runs on failure. This unit runs on a timer
#     and therefore sees the healthy case too, so it can clear the stamp —
#     without which a fault fixed and re-broken inside 24h would be silently
#     suppressed the second time, and the second time is the one that proves
#     the fix did not hold.
#
# The 24h debounce is right for this fault specifically: it is
# persistent-until-a-human-acts, so an hourly toast would be nagging rather
# than informing, and a nagged operator mutes the channel.
{ config, pkgs, lib, ... }:
let
  # Absolute store path, same reasoning as the ingest timer's
  # AGGREGATOR_NOTIFY_COMMAND: a bare `notify-send` would depend on whatever
  # PATH the user manager happened to inherit.
  notifyCommand = "${pkgs.libnotify}/bin/notify-send";

  # The PROBE: the packaged console script, out of the same derivation as the
  # writer below — a store path built from a pinned rev, not a file in a
  # checkout (see the header for why the checkout form was wrong). It is
  # stdlib-only by contract, so the wrapper's PYTHONPATH and the venv behind
  # it cost nothing at runtime: no torch, no spaCy, ~0.2 s against a 1.5 GB
  # cache.
  probeBin = "${pkgs.aggregator}/bin/aggregator-schema-probe";

  # The WRITER under test: the exact derivation aggregator-ingest.service
  # execs (`lib.getExe pkgs.aggregator` in aggregator-ingest-timer.nix), not
  # whatever a PATH search happens to turn up. See the header section on how
  # the writer is named for why this is a store path and not a profile entry.
  writerBin = lib.getExe pkgs.aggregator;

  healthScript = pkgs.writeShellApplication {
    name = "aggregator-schema-health";
    # findutils is NOT optional and was NOT here: the debounce below calls
    # `find`, which lives in findutils, never in coreutils. It resolved only
    # because the NixOS default user-unit PATH happens to carry findutils and
    # writeShellApplication appends that PATH rather than replacing it — i.e.
    # by luck, through the same ambient channel that left the writer
    # unresolvable. Named explicitly so it cannot go the same way.
    runtimeInputs = [ pkgs.coreutils pkgs.findutils pkgs.libnotify ];
    text = import ../../lib/script.nix ./aggregator-schema-health.sh {
      probeBin = probeBin;
      notifyCommand = notifyCommand;
    };
  };

  # Backstop for the detector itself dying — python missing from the closure,
  # the script killed, the run reaped by TimeoutStartSec, the script unable to
  # start at all. Reachable ONLY through OnFailure (no wantedBy, so it is
  # `static` and nothing can pull it in on its own).
  #
  # Now that an unhealthy VERDICT also fails the unit, this script runs in two
  # situations that want opposite treatment, and telling them apart is its main
  # job. See the header's OnFailure-siren section.
  unitFailure = import ../../lib/unit-failure.nix { inherit pkgs; };

  healthFailureNotifyScript =
    pkgs.writeShellScript "aggregator-schema-health-failure-notify" (import ../../lib/script.nix ./aggregator-schema-health-failure-notify.sh {
      coreutils = pkgs.coreutils;
      findutils = pkgs.findutils;
      notifyCommand = notifyCommand;
    });
in
{
  systemd.user.services.aggregator-schema-health = {
    description = "Aggregator: cache/reader/writer schema-skew check";
    unitConfig.OnFailure = "aggregator-schema-health-failure-notify.service";
    environment = {
      # Names the writer instead of leaving the probe to search a PATH that
      # has never contained it — the defect measured 2026-08-31 that made a
      # healthy verdict unreachable on every run. Set on the UNIT rather than
      # exported inside the script so `systemctl --user show -p Environment`
      # is the single place an operator (and tests/base.nix) reads which
      # writer is under test. See the header for why this derivation and not
      # a profile path.
      AGGREGATOR_WRITER_BIN = writerBin;
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${healthScript}/bin/aggregator-schema-health";
      # Type=oneshot disables TimeoutStartSec by DEFAULT, so without this a
      # wedged check holds the unit "activating" forever and every later tick
      # silently no-ops — a detector that has stopped detecting while looking
      # scheduled. The probe answers in ~0.2s against a 1.5 GB cache; 2
      # minutes is a runaway bound, not an expected cost.
      TimeoutStartSec = "2min";
      # The shared record reaches Claude sessions; the toast stays with the
      # verdict-aware, debounced OnFailure notifier below.
      ExecStopPost = [
        (unitFailure.user {
          summary = "aggregator recall detector failed or found recall unhealthy; its verdict is in the unit journal.";
          inspect = "journalctl --user -u aggregator-schema-health.service -n 100";
          toast = false;
        })
      ];
      StandardOutput = "journal";
      StandardError = "journal";
    };
  };

  # Activated only via OnFailure — no wantedBy on purpose.
  systemd.user.services.aggregator-schema-health-failure-notify = {
    description = "Desktop notification: aggregator recall detector failed";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${healthFailureNotifyScript}";
    };
  };

  systemd.user.timers.aggregator-schema-health = {
    description = "Aggregator: schema-skew check timer (hourly)";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Hourly. The skew itself only changes on a deploy or a `git pull`, so
      # this is not a poll of something fast-moving — it is a bound on how
      # long a broken index can sit unnoticed. Paired with the 24h notify
      # debounce, the operator hears about a standing fault once a day while
      # a NEW fault is caught within the hour.
      OnCalendar = "hourly";
      # A laptop that was asleep at the tick still gets checked on wake, and a
      # rebuild that lands mid-hour is caught without waiting for the boundary.
      Persistent = true;
      # Fire shortly after boot so a freshly-deployed host is checked promptly
      # — a deploy is precisely when the writer's pin can change underneath
      # the reader.
      OnBootSec = "10min";
      # Jitter, so this does not land on the same second as every other user
      # timer on this host.
      RandomizedDelaySec = "5min";
    };
  };
}
