# feature-vm-ctl: runs scripts/feature-vm.sh against fake `nix`, `systemd-run`,
# `systemctl`, `ssh` and QEMU, and pins what makes the default VM a sandbox
# rather than a copy of the host with its keys. Two reasons the harness does not
# show: `apply` builds as a child of the VM's memory lock, or it would wait
# forever behind the VM it updates; and it registers the new closure in the
# guest's Nix database because the guest shares the host's store, not its
# database.
#
# Run: nix build .#checks.x86_64-linux.feature-vm-ctl -L
{ pkgs }:
let
  fakeRunner = pkgs.writeShellScriptBin "nix-memory-run" ''
    [ "$1" = -- ] && shift
    exec "$@"
  '';
  tool = import ../scripts/feature-vm.nix { inherit pkgs; memoryRunner = fakeRunner; };
in
pkgs.runCommand "feature-vm-ctl-harness"
  {
    nativeBuildInputs = with pkgs; [ bash coreutils gnugrep git python3 ];
  } (import ../lib/script.nix ./feature-vm-ctl-harness.sh {
    tool = tool;
  })
