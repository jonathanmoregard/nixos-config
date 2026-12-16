# The desktop half of lib/unit-failure.nix's system records: root writes the
# record, the user manager owns the session bus. One path unit on the whole
# directory toasts every new record once, whichever unit wrote it.
{ lib, pkgs, ... }:
let
  unitFailure = import ../../lib/unit-failure.nix { inherit pkgs; };
in
{
  systemd.tmpfiles.rules = [ "d ${unitFailure.systemDir} 0755 root root -" ];

  # PathChanged on a directory fires on a record renamed into place and on a
  # deletion alike; toast-new decides which records are new.
  systemd.user.paths.unit-failure-toast = {
    wantedBy = [ "default.target" ];
    pathConfig.PathChanged = unitFailure.systemDir;
  };
  systemd.user.services.unit-failure-toast = {
    description = "Desktop notification: a system unit failed";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe unitFailure.bin} toast-new";
    };
  };
}
