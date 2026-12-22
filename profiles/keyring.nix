{ ... }:
{
  # Safe to import without lightdm: the lightdm PAM part lives in
  # modules/nixos/desktop.nix. vm-keyring asserts the /etc/pam.d/login lines.
  services.gnome.gnome-keyring.enable = true;
  security.pam.services.login.enableGnomeKeyring = true;
}
