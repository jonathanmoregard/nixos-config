{ pkgs
, # Directories scanned for cargo target dirs. Anything outside them is
  # never touched. Matches worktree-sweep's roots so the two agree on what
  # counts as disposable workspace.
  roots ? [ "$HOME/worktrees" "$HOME/Repos/nixos-config-worktrees" ]
, # A target dir untouched for this long is removed outright.
  maxAgeDays ? 14
, # Inside a target dir that is still active, artifacts older than this are
  # pruned individually by cargo-sweep.
  pruneAgeDays ? 14
}:

# cargo-target-sweep: reclaims Cargo target dirs that outlive their use
# inside worktrees that worktree-sweep rightly keeps (dirty, unmerged,
# recent). Deleting one is safe: klaffat builds through sccache, so a rebuild
# costs link time, and source, changes, branches and .git are never touched.
#
# Pass A removes a target dir untouched for maxAgeDays (detach, then `cargo
# clean`); pass B runs `cargo sweep --time` inside an active one. Unlike
# rm -rf, both act only on the manifest's own target dir, which `cargo
# metadata` must confirm.
#
# Fail closed (tests/cargo-target-sweep.nix): every predicate must hold or
# the directory is kept, with the reason logged. Parallel klaffat lanes run
# all the time, so the per-worktree Cargo lock and a fresh liveness scan
# gate every act.

let
  inherit (pkgs) lib;
  rootsStr = lib.concatStringsSep " " (map (r: ''"${r}"'') roots);
in
pkgs.writeShellApplication {
  name = "cargo-target-sweep";
  runtimeInputs = with pkgs; [
    cargo
    cargo-sweep
    coreutils
    findutils
    gawk
    gnugrep
    jq
    util-linux
  ];
  text = import ../lib/script.nix ./cargo-target-sweep.sh {
    maxAgeDays = toString maxAgeDays;
    pruneAgeDays = toString pruneAgeDays;
    rootsStr = rootsStr;
  };
}
