{ pkgs, ... }:
let
  networkOnline = import ./network-online-script.nix { inherit pkgs; };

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

  failureNotifyScript = pkgs.writeShellApplication {
    name = "nixos-config-fetch-failure-notify";
    runtimeInputs = [ pkgs.libnotify networkOnline ];
    text = builtins.readFile ./nixos-config-fetch-failure-notify.sh;
  };
in
{
  home.packages = [ fetchScript ];

  systemd.user.services = {
    nixos-config-fetch = {
      Unit = {
        Description = "Fetch latest NixOS config origin/main";
        OnFailure = [ "nixos-config-fetch-failure-notify.service" ];
      };
      Service = {
        Type = "oneshot";
        ExecStart = "${fetchScript}/bin/nixos-config-fetch";
        TimeoutStartSec = 180;
      };
    };

    nixos-config-fetch-failure-notify = {
      Unit.Description = "Notify when NixOS config fetch fails";
      Service = {
        Type = "oneshot";
        ExecStart = "${failureNotifyScript}/bin/nixos-config-fetch-failure-notify";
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
