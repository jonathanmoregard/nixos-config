# feature-vm-ctl: runtime-invocation harness for scripts/feature-vm.sh.
#
# Runs the real launcher against fake `nix`, `systemd-run`, `systemctl`,
# `ssh` and QEMU, and pins the invariants that make the default VM a
# sandbox rather than a copy of the host with its keys:
#
#   - no boot, locked or trusted, exports any key of the user's to the VM
#     (and a key copy an older launcher staged is removed);
#   - a locked boot cuts guest networking (restrict=on) and exports every
#     share read-only; --trusted is the only way to writable shares + net;
#   - --agent keeps the locked boot's shares and restrict=on, adds exactly
#     one forward (guest 10.0.2.100:443 -> the host's fixed
#     api.anthropic.com relay), and copies the Claude token into the VM
#     after every boot; without a token it refuses to start;
#   - `run` passes the guest command's exit code through and quotes
#     multi-argument commands;
#   - `apply` builds as a child of the VM's memory lock, not a competitor
#     (otherwise it waits forever behind the VM it is meant to update);
#   - `apply` registers the new closure in the guest's Nix database before
#     activating it (the guest store is the host's, its database is not);
#   - ssh to the VM checks its build-time host key (pinned known_hosts),
#     so commands never run on some other listener on localhost:2222;
#   - hostile host names are refused before they reach a nix attr path.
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
