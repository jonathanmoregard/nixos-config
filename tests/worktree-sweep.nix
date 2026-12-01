# worktree-sweep: runtime-invocation harness for the merged-or-inactive
# worktree sweeper (home/worktree-sweep-script.nix — the exact
# derivation the systemd user unit execs; asserted below via
# deployedExecStart, not a copy that can drift).
#
# Destructive automation ships only behind this harness. It builds a
# fixture bare repo + worktrees in the sandbox with real git, stubs
# `gh` (SWEEP_GH_BIN — writeShellApplication pins the real gh ahead of
# PATH, so a PATH stub can't shadow it), and asserts every fail-closed
# predicate:
#
#   merged exact tip + clean + no live cwd → DELETED immediately
#                                         (worktree AND branch)
#   unmerged + >7d old + clean + no cwd   → worktree DELETED, branch KEPT
#   dirty (untracked work)                 → kept, logged
#   live cwd                               → kept, logged
#     (via SWEEP_EXTRA_LIVE_CWDS — /proc can't be faked in the nix
#      sandbox, so the harness injects extra "live" paths; the real
#      /proc scan still runs in every mode. 2026-07-07 incident class:
#      deleting a running session's cwd ENOENT-broke all its hooks.)
#   gh failure on one old branch           → worktree deleted, branch kept
#   unmerged but younger than 7d            → kept, logged
#   merged but tip younger than 7d          → deleted immediately
#   merged PR head != old local tip         → worktree deleted, branch kept
#   locked / detached                       → kept, logged; detached tip's
#                                             local branch also stays protected
#   ignored non-Nix content                 → kept intact, logged
#   verified /nix/store result links        → unlinked before removal
#   result-like link outside /nix/store     → kept intact, logged
#   main worktree                          → never touched
#   branch w/o worktree: merged exact tip   → branch DELETED immediately
#   branch w/o worktree: unmerged           → kept, logged
#   gh outage (auth check fails)            → age-only cleanup still runs;
#                                             no branch deletion
#
# Run 3 covers discovery mode (the production path since 2026-08-17):
# repos are found from the worktree roots rather than named, so the
# harness also asserts the derivations that discovery adds —
#
#   two repos under one root            → both swept in one run
#   repo's own main checkout            → never a candidate (outside roots)
#   non-default branch (master) repo    → its default branch protected
#   non-GitHub origin                   → age-only worktree cleanup; branch kept
#   worktree outside every root         → kept, logged
#
# Run: nix build .#checks.x86_64-linux.worktree-sweep -L
{ pkgs, sweepScript, deployedExecStart }:

pkgs.runCommand "worktree-sweep-harness"
  {
    inherit deployedExecStart;
    sweep = "${sweepScript}/bin/worktree-sweep";
    nativeBuildInputs = with pkgs; [ bash git jq coreutils gnugrep ];
  } (builtins.readFile ./worktree-sweep-harness.sh)
