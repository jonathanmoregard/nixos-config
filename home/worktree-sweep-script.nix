{ pkgs
, # Directories scanned for git worktrees. Every worktree found under a
  # root is a deletion CANDIDATE; anything outside them is never touched,
  # which is what keeps a repo's own main checkout (e.g. ~/.claude) safe.
  roots ? [ "$HOME/Repos/nixos-config-worktrees" "$HOME/worktrees" ]
, maxAgeDays ? 7
}:

# worktree-sweep — delete merged or inactive worktrees and merged branches
# across every repo that has a worktree under one of `roots`. PRs merge by
# SQUASH, so `git branch --merged` never matches; GitHub PR state is the
# source of truth and `branch -D` (not -d) is required — which is exactly
# why every predicate below fails closed.
#
# Repos are DISCOVERED, not configured: each candidate worktree is resolved
# to its owning repo via `git rev-parse --git-common-dir`, and that repo's
# slug and default branch are read from its own git config. A new repo with
# a worktree under a root is swept with no edit here. Repositories without
# GitHub PR state still get reversible age-only worktree cleanup; their local
# branches are preserved.
#
# FAIL-CLOSED CONTRACT (asserted by tests/worktree-sweep.nix): eligibility
# needs an exact-tip merged PR OR a tip commit at least maxAgeDays old. Every
# safety predicate below must still positively hold. Missing PR state can
# authorize only reversible age cleanup, never branch deletion. One journal
# line per decision.
#
# Worktree eligibility (EITHER may hold):
#   1. a merged PR exists whose headRefOid equals the local branch tip
#      — tip equality also proves no post-merge commits would be lost
#        to `branch -D`
#   2. branch tip commit is older than maxAgeDays
#
# Mandatory safety predicates (ALL must hold):
#   3. worktree is branch-backed, inside a configured root, and unlocked
#   4. `git status --porcelain` is empty and ignored content contains only
#      conventional Nix result symlinks with verified /nix/store targets
#   5. no live process cwd (/proc/*/cwd) resolves inside the worktree
#      — 2026-07-07 incident: a directory deleted under a running
#        Claude session ENOENT-broke every hook in it (posix_spawn)
#   6. result/result-* symlinks, if present, point into /nix/store
#
# Exact-tip merged worktrees lose both worktree and branch immediately.
# Age-only worktrees lose only the worktree; their branch is preserved.
# Branches without worktrees require predicate 1, then `branch -D`. Only
# repos discovered through a worktree are scanned this way — a repo that
# has never had a worktree under a root is never touched at all.
#
# Env overrides — FOR THE TEST HARNESS ONLY (tests/worktree-sweep.nix).
# Production runs (the systemd user timer) must not set these:
#   SWEEP_ROOTS            colon-separated worktree roots (discovery mode)
#   SWEEP_BARE_REPO        single-repo mode: sweep exactly this repo
#   SWEEP_WORKTREES_DIR    single-repo mode: its allowed worktree root
#   SWEEP_REPO_SLUG        single-repo mode: slug instead of deriving one
#   SWEEP_PROTECTED_BRANCH single-repo mode: default branch to protect
#   SWEEP_GH_BIN           gh executable (stubbed in the harness —
#                          runtimeInputs pins the real gh ahead of
#                          PATH, so a PATH stub can't shadow it)
#   SWEEP_EXTRA_LIVE_CWDS  colon-separated paths treated as live cwds
#                          IN ADDITION to the /proc scan, which always
#                          runs (/proc can't be faked in the sandbox)
let
  defaultRoots = builtins.concatStringsSep ":" roots;
in
pkgs.writeShellApplication {
  name = "worktree-sweep";
  runtimeInputs = with pkgs; [ git jq coreutils ];
  text = import ../lib/script.nix ./worktree-sweep.sh {
    nix_inherit_pkgs = (import ./gh-host-token.nix { inherit pkgs; }).gh;
    maxAgeDays = toString maxAgeDays;
    defaultRoots = defaultRoots;
  };
}
