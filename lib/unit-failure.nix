# The failure record every unit on this host shares: how a failed unit reaches
# the next Claude session, since a toast alone reaches nobody who can fix it.
#
#   serviceConfig.ExecStopPost = [ (unitFailure.system { summary = "…"; }) ];
#   Service.ExecStopPost = [ (unitFailure.user { summary = "…"; quietOffline = true; }) ];
#
# ExecStopPost rather than OnFailure=: systemd passes it the run's verdict on
# success and failure alike, so one command writes the record on a failure and
# clears it on the next clean run. `+` runs it outside the unit's sandbox and,
# for system units, as root (the record directory is root's).
#
# System records are toasted by the user session (modules/nixos/unit-failures.nix,
# which a system caller imports); user units toast their own, suppressed offline
# when quietOffline is set.
#
# summary        one line for the record and the toast: what failed, likely why.
# summaryCommand argv printing the summary instead, run after the run, as root
#                for system units.
# inspect        system units only: where to look; defaults to the unit's journal.
#                A user record is user-writable, so its inspect is never shown;
#                name a user unit's log or outcome file in its summary.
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
