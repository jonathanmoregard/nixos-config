{ pkgs, sweepScript, deployedExecStart, deployedTimer, worktreeSweepTimer }:
# Fail-closed contract harness for cargo-target-sweep.
#
# Destructive automation ships only behind a test that proves each KEEP
# predicate actually keeps. Every arm builds a real fixture and asserts on
# the sweep's own journal output and on what survives on disk.
#
# FIXTURES ARE REAL CARGO BUILDS. An earlier revision hand-wrote plausible
# files into `target/`, which passed every arm while testing almost nothing:
# `cargo sweep --time` reads `.fingerprint` metadata to decide what to prune,
# so against a hand-made tree it cleaned 0 bytes and pass B was never
# exercised (measured 2026-11-11). Every fixture here is produced by an
# actual `cargo build --offline` of a dependency-free lib crate — rlib only,
# so no linker is needed in the sandbox.
#
# The arms that matter most are the negative ones: a directory merely NAMED
# `target`, a target dir a lane is building in, and a manifest whose target
# dir cargo resolves somewhere else. Those are the three ways this job could
# destroy work it must not touch.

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
  # Passed as derivation attributes, matching tests/worktree-sweep.nix:
  # home-manager renders ExecStart as a list, and Nix coerces it to the
  # plain path here. Comparing it inside Nix with toJSON would instead
  # compare `["..."]` against `"..."` and fail on the brackets alone.
  inherit deployedExecStart;
  inherit (deployedTimer) OnCalendar RandomizedDelaySec;
  wtOnCalendar = worktreeSweepTimer.OnCalendar;
  wtRandomizedDelaySec = worktreeSweepTimer.RandomizedDelaySec;
} (import ../lib/script.nix ./cargo-target-sweep-contract.sh {
  sweepScript = sweepScript;
})
