{ pkgs, lib, ... }:
{
  home.packages = with pkgs; [
    mint-themes
    mint-y-icons
    bibata-cursors
  ];

  dconf.settings = {
    "org/cinnamon/desktop/interface" = {
      gtk-theme = "Mint-Y-Dark-Red";
      icon-theme = "Mint-Y-Red";
      cursor-theme = "Bibata-Modern-Classic";
      cursor-size = 24;
    };

    "org/cinnamon/theme" = {
      name = "Mint-Y-Dark-Red";
    };

    "org/cinnamon" = {
      enabled-applets = [
        "panel1:left:0:menu@cinnamon.org:0"
        "panel1:left:1:separator@cinnamon.org:1"
        "panel1:left:2:grouped-window-list@cinnamon.org:2"
        "panel1:right:0:desaturate-all@hkoosha:3"
        "panel1:right:1:systray@cinnamon.org:4"
        "panel1:right:2:xapp-status@cinnamon.org:5"
        "panel1:right:3:notifications@cinnamon.org:6"
        "panel1:right:4:printers@cinnamon.org:7"
        "panel1:right:5:removable-drives@cinnamon.org:8"
        "panel1:right:6:keyboard@cinnamon.org:9"
        "panel1:right:7:favorites@cinnamon.org:10"
        "panel1:right:8:network@cinnamon.org:11"
        "panel1:right:9:sound@cinnamon.org:12"
        "panel1:right:10:power@cinnamon.org:13"
        "panel1:right:11:calendar@cinnamon.org:14"
        "panel1:right:12:cornerbar@cinnamon.org:15"
      ];
      number-workspaces = 4;
    };

    "org/cinnamon/desktop/wm/preferences" = {
      tile-maximize = true;
    };

    "org/cinnamon/panels-enabled" = {
      panel-heights = "['1:47']";
    };

    "org/gnome/desktop/interface" = {
      gtk-theme = "Mint-Y-Dark-Red";
      icon-theme = "Mint-Y-Red";
      cursor-theme = "Bibata-Modern-Classic";
    };

    "org/cinnamon/settings-daemon/plugins/color" = {
      night-light-enabled = true;
      night-light-temperature = 2400;
      night-light-schedule-automatic = true;
      night-light-latitude = 59.2;
      night-light-longitude = 18.03;
    };

    "org/cinnamon/settings-daemon/plugins/power" = {
      lid-close-ac-action = "suspend";
      lid-close-battery-action = "suspend";
      sleep-display-ac = 1800;
      sleep-display-battery = 1800;
    };

    "org/gnome/desktop/peripherals/keyboard" = {
      repeat-interval = 30;
      delay = 500;
    };

    "org/cinnamon/desktop/peripherals/touchpad" = {
      two-finger-scroll-enabled = true;
      natural-scroll = false;
    };
  };

  # desaturate-all applet — cloned at activation time if missing
  home.activation.installDesaturateApplet = lib.hm.dag.entryAfter ["writeBoundary"] (import ../lib/script.nix ./activation-install-desaturate-applet.sh {
    git = pkgs.git;
  });
}
