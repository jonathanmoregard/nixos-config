{ pkgs, sweepScript, deployedExecStart, deployedTimer, worktreeSweepTimer }:
# Fail-closed contract harness for cargo-target-sweep: every arm builds a real
# fixture and asserts on the sweep's journal output and on what survives on disk.
#
# Fixtures are real `cargo build --offline` runs of a dependency-free lib crate
# (rlib only, no linker needed): `cargo sweep --time` reads `.fingerprint`
# metadata, so on a hand-made tree it prunes nothing.

pkgs.runCommand "cargo-target-sweep-contract"
{
  nativeBuildInputs = [
    sweepScript
    pkgs.cargo
    pkgs.rustc
    pkgs.coreutils
    pkgs.diffutils
    pkgs.findutils
    pkgs.gnugrep
    pkgs.inotify-tools
    pkgs.python3
    pkgs.systemd
    pkgs.util-linux
  ];
  # Passed as derivation attributes, as in tests/worktree-sweep.nix:
  # home-manager renders ExecStart as a list, which Nix coerces to the plain
  # path here; toJSON would compare `["..."]` against `"..."`.
  inherit deployedExecStart;
  inherit (deployedTimer) OnCalendar RandomizedDelaySec;
  wtOnCalendar = worktreeSweepTimer.OnCalendar;
  wtRandomizedDelaySec = worktreeSweepTimer.RandomizedDelaySec;
} (import ../lib/script.nix ./cargo-target-sweep-contract.sh {
  sweepScript = sweepScript;
})
