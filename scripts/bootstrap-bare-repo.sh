#!/usr/bin/env bash
# Converts ~/Repos/nixos-config from a symlink to /etc/nixos into a bare repo,
# with worktrees as the only working trees. Refuses on uncommitted, unpushed,
# stashed or untracked work. Run interactively: destructive on first run.

set -euo pipefail

OLD=~/Repos/nixos-config           # currently a symlink to /etc/nixos
ETC=/etc/nixos                     # the actual checkout
BARE=~/Repos/nixos-config

# Pre-flight: refuse on any work that is not on origin.
cd "$ETC"
if [ -n "$(git status --porcelain)" ]; then
  echo "abort: $ETC has uncommitted/untracked changes" >&2
  git status --short >&2
  exit 1
fi
if git stash list | grep -q .; then
  echo "abort: $ETC has stashed changes; pop or drop first" >&2
  exit 1
fi
local_only=$(git for-each-ref --format='%(refname:short)' refs/heads/ \
  | while read -r b; do
      git rev-parse --verify "origin/$b" >/dev/null 2>&1 || echo "$b"
    done)
if [ -n "$local_only" ]; then
  echo "abort: local-only branches not on origin (push or delete first):" >&2
  echo "$local_only" >&2
  exit 1
fi
for b in $(git for-each-ref --format='%(refname:short)' refs/heads/); do
  if [ -n "$(git log "origin/$b..$b" --oneline 2>/dev/null)" ]; then
    echo "abort: branch $b has unpushed commits" >&2
    exit 1
  fi
done

# Convert: /etc/nixos is root-owned, hence sudo.
sudo systemctl stop nixos-deploy.service 2>/dev/null || true
git clone --bare git@github.com:jonathanmoregard/nixos-config.git "${BARE}.new"
sudo rm "$OLD"   # the symlink
mv "${BARE}.new" "$BARE"
git -C "$BARE" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
mkdir -p ~/Repos/nixos-config-worktrees
git -C "$BARE" worktree add ../nixos-config-worktrees/main main

# /etc/nixos is now disconnected from ~/Repos; bootstrap-deploy-target.sh turns
# it into its own root-owned clone.
echo "Bare conversion done. Run scripts/bootstrap-deploy-target.sh next."
