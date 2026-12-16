# The failure record every unit on this host shares — the durable channel by
# which a failed unit reaches the next Claude session (2026-08-31 constraint:
# a toast alone reaches nobody who can fix it).
#
#   serviceConfig.ExecStopPost = [ (unitFailure.system { summary = "…"; }) ];
#   Service.ExecStopPost = [ (unitFailure.user { summary = "…"; quietOffline = true; }) ];
#
# One ExecStopPost per unit, not an OnFailure= notifier unit: systemd hands
# ExecStopPost the run's verdict ($SERVICE_RESULT, $EXIT_STATUS,
# $INVOCATION_ID) on success AND failure, so the same command writes the
# record on a failure and clears it on the next clean run, and the per-unit
# summary rides along as an argument. `+` runs it outside the unit's sandbox
# and, for system units, as root (the record directory is root's).
#
# system → /var/lib/unit-failures/<unit>.json; the user session toasts it
#          (modules/nixos/unit-failures.nix, which a system caller imports).
# user   → ~/.local/state/claude-unit-failures/<unit>.json, and a toast from
#          the unit itself, suppressed offline when quietOffline is set.
#
# summary        one line for the record and the toast: what failed, likely why.
# summaryCommand argv printing the summary instead, run as root for system
#                units, after the run (security-batch: the run's own verdict).
# inspect        system units: where to look; defaults to the unit's journal.
#                User units take no inspect: their record is user-writable, so
#                the SessionStart hook (unit-failure-health.py) never shows a
#                user record's inspect and points at the unit's journal itself.
#                Name a user unit's own log or outcome file in its summary.
# toast          user units: false when the unit raises its own toast.
{ pkgs }:
let
  lib = pkgs.lib;
  systemDir = "/var/lib/unit-failures";
  networkOnline = import ../home/network-online-script.nix { inherit pkgs; };

  bin = pkgs.writeShellApplication {
    name = "unit-failure";
    runtimeInputs = [ pkgs.coreutils pkgs.gawk pkgs.inotify-tools pkgs.jq pkgs.libnotify pkgs.systemd networkOnline ];
    text = import ./script.nix ./unit-failure.sh { inherit systemDir; };
  };

  exec = mode: { summary ? null, summaryCommand ? null, inspect ? null, toast ? true, quietOffline ? false }:
    assert lib.assertMsg ((summary == null) != (summaryCommand == null))
      "unit-failure: give exactly one of summary and summaryCommand";
    assert lib.assertMsg (mode == "system" || inspect == null)
      "unit-failure: a user record's inspect never reaches Claude; name the unit's log or outcome file in its summary";
    let
      spec = pkgs.writeText "unit-failure-spec.json" (builtins.toJSON (
        lib.filterAttrs (_: v: v != null) { inherit summary summaryCommand inspect toast quietOffline; }
      ));
    in
    "+${lib.getExe bin} record ${mode} %N ${spec}";
in
{
  inherit bin systemDir;
  system = exec "system";
  user = exec "user";
}
