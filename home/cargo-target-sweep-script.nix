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

# cargo-target-sweep — reclaim Cargo build artifacts whose lifetime has come
# uncoupled from the worktree that owns them.
#
# WHY THIS EXISTS. On 2026-11-10 `~/worktrees` held 2.26 TB, ~60% of a 3.7 TB
# disk, and 2.2 TB of that (97%) was cargo `target/`. 85 of 172 target dirs
# had September or October mtimes while their worktrees were legitimately
# alive. worktree-sweep correctly refuses to remove those worktrees — dirty,
# unmerged, or recently active — so the artifacts were never reachable by any
# existing cleanup. A worktree can be alive while its target/ is a month dead.
#
# WHY DELETION IS SAFE HERE. klaffat's flake sets RUSTC_WRAPPER=sccache
# (~/.cache/sccache) precisely so that target dirs are disposable: its own
# comment says "rebuilds after target cleanup reuse ~/.cache/sccache instead".
# Removing a target dir costs link time, not compile time. Source, dirty
# working-tree changes, branches and .git are never touched by anything here.
#
# TWO PASSES, both liveness-gated:
#   A. target dir untouched >= maxAgeDays  -> detached, then removed via
#                                             `cargo clean`
#   B. target dir still active             -> `cargo sweep --time` prunes only
#                                             the stale artifacts inside it
# Pass B is what keeps long-lived worktrees from silently re-accumulating;
# pass A is what reclaims the backlog.
#
# WHY `cargo clean` AND `cargo sweep`, NOT `rm -rf`. Both are scoped by
# construction: they can only ever touch the target directory belonging to the
# manifest they are handed. A stray root or a symlinked path cannot turn
# either into a recursive delete of something else. That scoping is only as
# good as the target directory cargo actually resolves, which is why
# predicate (4) below pins it rather than assuming it.
#
# FAIL-CLOSED CONTRACT (asserted by tests/cargo-target-sweep.nix). Every
# predicate must positively hold or the directory is kept, and the reason is
# logged. Silence is never consent.
#
#   1. path matches <root>/*/target and resolves (after symlink resolution)
#      to a location still inside that root
#   2. it really is a Cargo target dir — CACHEDIR.TAG with Cargo's own
#      signature, .rustc_info.json, or a profile .fingerprint dir. This is
#      what stops a directory merely NAMED `target` from being deleted.
#   3. a Cargo.toml sits beside it, so the scoped tool has a manifest
#   4. `cargo metadata` resolves that manifest's target directory to exactly
#      this path. CARGO_TARGET_DIR is not the only way to redirect it:
#      CARGO_BUILD_TARGET_DIR and `build.target-dir` in any .cargo/config.toml
#      on the cwd ancestry (notably ~/.cargo/config.toml, which IS on it when
#      this runs as a user unit) redirect it too. Measured 2026-11-11: with
#      CARGO_BUILD_TARGET_DIR set, `cargo metadata` reported the redirected
#      path — so asking cargo is the check, and unsetting is only the belt.
#   5. the per-worktree Cargo lock (.klaffat-cargo.lock) can be taken
#      non-blocking — the same lock ~/Repos/klaffat/scripts/with-cargo-lock
#      takes, so a lane holding it is never interrupted — and, once taken,
#      no OTHER process holds the lock file open: with-cargo-lock opens it
#      and then blocks in flock(), so an open fd on it is a waiting lane
#   6. no live process has cwd, an open fd, or a mapped file inside it
#      — mapped files matter: a running rustc maps .rlib/.so straight out
#        of the target dir without holding a conventional fd
#      — this check is taken FRESH, per directory, while the lock is held,
#        and is the last thing before acting. An earlier revision took one
#        /proc snapshot up front; a `cargo` started by hand after that
#        snapshot (it takes no klaffat lock) would have been swept
#        mid-build. One snapshot per candidate costs ~0.05s.
#      — it cannot close the window on its own: a `cargo` that starts
#        between the check and the rename keeps its files through the
#        rename. So the check is asked AGAIN on the detached path, where
#        anything that opened files before the rename is still visible and
#        nothing new can arrive (a newcomer resolves `target`, which is now
#        a fresh directory). A hit there moves the directory back.
#
# Predicates 5 and 6 are what make this safe against the standing constraint
# that parallel klaffat lanes run constantly: destroying a lane's target dir
# mid-build loses hours and can corrupt a run reporting into a PR.
#
# WHY PASS A DETACHES BEFORE CLEANING. `cargo clean` unlinks everything in the
# target dir — including the lock file this sweep is holding. Measured
# 2026-11-11: with the sweep still holding its fd, a competing lane recreated
# .klaffat-cargo.lock (new inode) and took the flock immediately, i.e. the
# mutual exclusion is gone the moment the clean starts, exactly while the
# files are disappearing. So pass A renames `target` to
# `target.sweeping.<pid>` first — one atomic rename in the parent directory —
# and cleans the detached path. A lane arriving mid-delete then creates a
# fresh empty `target/` and builds into it: a cold build, never a build whose
# files vanish underneath it. A sweep killed between the rename and the clean
# leaves a detached dir behind, which the next run adopts (see ADOPT below),
# gated on the recorded pid no longer existing.
#
# Age is deliberately NOT read from the target dir's own mtime, nor from its
# depth-1 entries — see the comment at the age computation. Getting that wrong
# makes the job delete directories that are being built into right now.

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
