# vm-autodoro: the shared pre-push hook composed by home/git-hooks.nix sits in
# the global hooks dir, carries the autodoro-reload dispatch, always exits 0 and
# parses. File checks only: probing autodoro.service through `systemctl --user`
# runs into user@1000.service / PAM session timing.
#
# Run: nix build .#checks.x86_64-linux.vm-autodoro -L
{ pkgs, inputs }:
(import ./lib/common.nix { inherit pkgs inputs; }).mkTest {
  name = "vm-autodoro";
  testScript = ''
    workstation.wait_for_unit("multi-user.target")
    workstation.wait_for_unit("home-manager-jonathan.service")

    hook = "/home/jonathan/.config/git/hooks/pre-push"
    workstation.succeed(f"test -x {hook}")

    workstation.succeed(f"grep -q '^# autodoro-reload$' {hook}")

    # Unconditional exit 0 so any dispatch failure never blocks the push.
    workstation.succeed(f"grep -q '^exit 0$' {hook}")

    # Syntax gate: bash must parse the composed hook.
    workstation.succeed(f"${pkgs.bash}/bin/bash -n {hook}")
  '';
}
