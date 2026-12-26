{ pkgs
, # Every worktree under a root is a deletion candidate; anything
  # outside the roots is never touched, which keeps a repo's own main checkout
  # safe.
  roots ? [ "$HOME/Repos/nixos-config-worktrees" "$HOME/worktrees" ]
, maxAgeDays ? 7
}:

# worktree-sweep: delete merged or inactive worktrees and merged branches in
# every repo that has a worktree under `roots` (found through
# --git-common-dir). PRs merge by squash, so `git branch --merged` never
# matches: GitHub PR state decides and `branch -D` is required, which is why
# every check fails closed.
#
# Eligible: a merged PR whose headRefOid equals the branch tip (worktree and
# branch go), or a tip older than maxAgeDays (worktree only). Kept anyway
# unless branch-backed, inside a root, unlocked, clean apart from Nix result
# symlinks, and no live process has its cwd inside, since deleting it breaks
# that session's hooks. A branch without a worktree needs the merged PR; a repo
# without PR state gets age-only cleanup.
#
# SWEEP_* variables are overrides for tests/worktree-sweep.nix that production
# never sets. SWEEP_GH_BIN exists because a PATH stub cannot shadow the pinned
# gh; SWEEP_EXTRA_LIVE_CWDS adds to the /proc scan, never replaces it.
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
