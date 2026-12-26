#!/usr/bin/env bash
# Bind /tmp onto /mnt/tmp, so the nix build sandbox and VM test disks (several
# GB per lane) do not fill the runner's small root disk.
#
# Must run before determinate-nix-action and mount-nix-loop.sh: the nix daemon
# caches TMPDIR at install time. The build steps set TMPDIR=/mnt/tmp to match.

set -euo pipefail

# Before any early return: the build steps always export TMPDIR=/mnt/tmp, and
# nix creates temp dirs under it while fetching flake inputs.
sudo mkdir -p /mnt/tmp
sudo chmod 1777 /mnt/tmp

# Where /mnt is on the root filesystem, binding /tmp there would put the VM
# disks on the very disk this protects.
if [ "$(stat -c %d /mnt)" = "$(stat -c %d /)" ]; then
  echo "::warning::/mnt shares the root filesystem on this runner; leaving /tmp in place rather than adding root-disk pressure"
  df -h / /tmp
  exit 0
fi

# Compare filesystems, not `mountpoint -q`: a tmpfs /tmp is a mountpoint, and
# would leave multi-GB VM disks in RAM.
if [ "$(stat -c %d /tmp)" = "$(stat -c %d /mnt/tmp)" ]; then
  echo "/tmp already shares the /mnt filesystem; nothing to do"
  exit 0
fi

if [ -n "$(sudo ls -A /tmp 2>/dev/null)" ]; then
  sudo cp -a /tmp/. /mnt/tmp/ 2>/dev/null || true
fi
sudo mount --bind /mnt/tmp /tmp
sudo chmod 1777 /tmp
df -h /tmp
