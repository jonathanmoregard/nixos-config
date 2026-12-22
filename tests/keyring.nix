# vm-keyring: pam_gnome_keyring in /etc/pam.d/login, which lightdm substacks.
# `use_authtok` on its password line lets `passwd` re-key the login keyring, so
# Chrome is not left on the old password. Only the PAM lines are checked.
#
# Run: nix build .#checks.x86_64-linux.vm-keyring -L
{ pkgs, inputs }:
(import ./lib/common.nix { inherit pkgs inputs; }).mkMinimalTest {
  name = "vm-keyring";
  extraModules = [ ../profiles/keyring.nix ];
  testScript = ''
    workstation.wait_for_unit("multi-user.target")

    workstation.succeed(
        "grep -q 'password.*pam_gnome_keyring.*use_authtok' /etc/pam.d/login"
    )
    workstation.succeed("grep -q 'auth.*pam_gnome_keyring' /etc/pam.d/login")
    workstation.succeed("grep -q 'session.*pam_gnome_keyring' /etc/pam.d/login")
  '';
}
