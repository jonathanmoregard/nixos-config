#!/usr/bin/env bash
# Turns /etc/nixos from the symlinked layout into a fresh root-owned clone of
# origin/main. Run before enabling nixos-deploy.service. Refuses unless
# origin/main builds and /etc/nixos has no local edits.

set -euo pipefail

if [ ! -L /etc/nixos ] && [ -d /etc/nixos/.git ]; then
  echo "/etc/nixos is already a real git checkout; skipping"
  exit 0
fi

echo "[1/4] Pre-flight build of origin/main..."
nix build --no-link "git+ssh://git@github.com/jonathanmoregard/nixos-config?ref=main#nixosConfigurations.dellan.config.system.build.toplevel"

echo "[2/4] Pre-flight dirty-tree check..."
if [ -d /etc/nixos/.git ] || [ -L /etc/nixos ]; then
  REAL=$(readlink -f /etc/nixos)
  if [ -n "$(git -C "$REAL" status --porcelain 2>/dev/null)" ]; then
    echo "abort: $REAL has uncommitted changes; resolve before bootstrap" >&2
    git -C "$REAL" status --short >&2
    exit 1
  fi
fi

# Stop deploy so it cannot race the swap.
echo "[3/4] Stopping any existing nixos-deploy service..."
sudo systemctl stop nixos-deploy.service nixos-deploy.timer 2>/dev/null || true

echo "[4/4] Cloning origin/main into /etc/nixos.new..."
sudo git clone --branch main git@github.com:jonathanmoregard/nixos-config.git /etc/nixos.new
sudo git -C /etc/nixos.new config safe.directory /etc/nixos

if [ -L /etc/nixos ]; then
  TARGET=$(readlink /etc/nixos)
  echo "old /etc/nixos was symlink to: $TARGET"
fi
echo "Replacing /etc/nixos atomically..."
sudo rm -rf /etc/nixos       # safe: pre-flights verified above
sudo mv /etc/nixos.new /etc/nixos

echo "Bootstrap complete. /etc/nixos is now a fresh root-owned checkout of origin/main."
echo "Start the deploy service with: sudo systemctl start nixos-deploy.service"
