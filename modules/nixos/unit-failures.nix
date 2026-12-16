# The desktop half of lib/unit-failure.nix's system records: root writes the
# record, the user manager owns the session bus. One watcher on the whole
# directory toasts every new record once, whichever unit wrote it (why a
# watcher and not a path unit: `toast_watch` in lib/unit-failure.sh).
{ lib, pkgs, ... }:
let
  unitFailure = import ../../lib/unit-failure.nix { inherit pkgs; };
in
{
  systemd.tmpfiles.rules = [ "d ${unitFailure.systemDir} 0755 root root -" ];

  systemd.user.services.unit-failure-toast = {
    description = "Desktop notification: a system unit failed";
    wantedBy = [ "default.target" ];
    serviceConfig = {
      ExecStart = "${lib.getExe unitFailure.bin} toast-watch";
      Restart = "on-failure";
      RestartSec = "5s";
    };
  };
}
