{ pkgs, ... }:
let
  unitFailure = import ../lib/unit-failure.nix { inherit pkgs; };

  fetchScript = pkgs.writeShellApplication {
    name = "nixos-config-fetch";
    runtimeInputs = with pkgs; [
      coreutils
      git
    ];
    text = import ../lib/script.nix ./nixos-config-fetch.sh {
      git = pkgs.git;
    };
  };
in
{
  home.packages = [ fetchScript ];

  systemd.user.services = {
    nixos-config-fetch = {
      Unit.Description = "Fetch latest NixOS config origin/main";
      Service = {
        Type = "oneshot";
        ExecStart = "${fetchScript}/bin/nixos-config-fetch";
        TimeoutStartSec = 180;
        ExecStopPost = [
          (unitFailure.user {
            summary = "NixOS config fetch failed; origin/main in the nixos-config anchor is stale.";
            quietOffline = true;
          })
        ];
      };
    };
  };

  systemd.user.timers.nixos-config-fetch = {
    Unit.Description = "Fetch NixOS config origin/main every 30 minutes";
    Timer = {
      OnCalendar = "*:0/30";
      AccuracySec = "5min";
      RandomizedDelaySec = "5min";
      Persistent = true;
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
