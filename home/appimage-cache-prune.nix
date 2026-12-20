{ pkgs, ... }:
# At login, remove appimage-run extractions that a self-updated AppImage
# (Wispr Flow, Beeper; modules/nixos/laptop.nix) left behind. The keep and
# remove rules are in home/appimage-cache-prune.sh.
let
  pruneScript = import ./appimage-cache-prune-script.nix { inherit pkgs; };
in
{
  systemd.user.services.appimage-cache-prune = {
    Unit.Description = "Remove appimage-run extractions a newer version replaced";
    Service = {
      Type = "oneshot";
      # tests/appimage-cache-prune.nix asserts this is the derivation it tested.
      ExecStart = "${pruneScript}/bin/appimage-cache-prune";
      Nice = 15;
      IOSchedulingClass = "idle";
    };
    Install.WantedBy = [ "default.target" ];
  };
}
