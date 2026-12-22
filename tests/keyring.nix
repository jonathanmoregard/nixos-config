# vm-keyring: `passwd` re-keys the login keyring, so Chrome is not left on the
# old password. lightdm substacks login, so /etc/pam.d/login is the file that
# matters, and `use_authtok` on its password line passes the new password on.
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
