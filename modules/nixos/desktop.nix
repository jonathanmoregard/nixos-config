{ pkgs, ... }:
{
  services.xserver = {
    enable = true;
    desktopManager.cinnamon.enable = true;
    displayManager.lightdm.enable = true;
  };

  # Silence the X11 bell in the LightDM greeter, which runs as `lightdm` with its
  # own dconf state, out of reach of home/cinnamon.nix's audible-bell setting.
  # display-setup-script, not greeter-setup-script, which autologin skips. The
  # sentinel lets the vm-desktop test wait for this hook deterministically.
  services.xserver.displayManager.lightdm.extraSeatDefaults = ''
    display-setup-script=${pkgs.writeShellScript "lightdm-disable-bell" ''
      ${pkgs.xset}/bin/xset b off
      touch /run/x11-bell-silenced
    ''}
  '';

  # gnome-keyring lives in profiles/keyring.nix; the lightdm PAM hook stays here
  # with the display manager.
  security.pam.services.lightdm.enableGnomeKeyring = true;

  # pinentry-gnome3 matches Cinnamon's GTK stack, so seahorse and CLI gpg share
  # one passphrase prompt.
  programs.gnupg.agent = {
    enable = true;
    pinentryPackage = pkgs.pinentry-gnome3;
  };

  # Claude Desktop, repackaged by the aaddrick/claude-desktop-debian overlay
  # (flake.nix). System scope, as a shared GUI application.
  environment.systemPackages = [ pkgs.claude-desktop ];

  # Google Chrome: set Google as default search engine (recommended, user can override)
  environment.etc."opt/google/chrome/policies/recommended/search.json" = {
    text = builtins.toJSON {
      DefaultSearchProviderEnabled = true;
      DefaultSearchProviderName = "Google";
      DefaultSearchProviderSearchURL = "https://www.google.com/search?q={searchTerms}";
      DefaultSearchProviderKeyword = "google.com";
    };
    mode = "0644";
  };
}
