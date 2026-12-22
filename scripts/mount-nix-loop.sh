#!/usr/bin/env bash
# Mounts /nix on a sparse loopback file on /mnt: hosted ubuntu runners have far
# more room on /mnt than on /, and this takes seconds where freeing space on /
# takes minutes. Must run before any nix install.

set -euo pipefail

if mountpoint -q /nix 2>/dev/null; then
  echo "/nix is already a mountpoint; nothing to do"
  exit 0
fi

# Sparse via truncate: fallocate reserves the whole image up front and fails at
# once on runners with a smaller /mnt.
#
# Sized from free space. On a separate /mnt disk an oversized image only ENOSPCs
# inside the loopback, so BASELINE_K is a floor there. Where /mnt shares the root
# filesystem it would exhaust root and kill the runner's worker without a log, so
# the image stays within what the filesystem can spare. The reserves leave room
# for the build temp dirs on /mnt, and on the shared shape for the runner's _diag.
RESERVE_SEPARATE_K=$((10 * 1024 * 1024))
RESERVE_COLLAPSED_K=$((12 * 1024 * 1024))
BASELINE_K=$((60 * 1024 * 1024))  # floor on a separate /mnt disk
ADVISORY_K=$((20 * 1024 * 1024))  # warn, not refuse: a capped image only ENOSPCs inside
                                  # the loopback, so a failing build stays legible

sudo mkdir -p /mnt

# Classify with df, the tool that measures. Unreadable counts as collapsed,
# since "separate" is the guess that over-commits. Not `stat -c %d`: btrfs
# subvolumes and a failed stat both read as separate.
mnt_src=$(df --output=source /mnt 2>/dev/null | tail -1 | tr -d ' ' || true)
root_src=$(df --output=source / 2>/dev/null | tail -1 | tr -d ' ' || true)
if [ -n "$mnt_src" ] && [ -n "$root_src" ] && [ "$mnt_src" != "$root_src" ]; then
  shape=separate
  reserve_k=$RESERVE_SEPARATE_K
else
  shape=collapsed
  reserve_k=$RESERVE_COLLAPSED_K
  if [ -z "$mnt_src" ] || [ -z "$root_src" ]; then
    echo "::warning::could not identify the filesystem backing /mnt; assuming it shares the root filesystem"
  fi
fi

avail_k=$(df --output=avail -k /mnt | tail -1 | tr -d ' ')
case "$avail_k" in
  '' | *[!0-9]*)
    echo "::error::could not read available space on the filesystem backing /mnt (got '${avail_k}')"
    df -h / /mnt
    exit 1
    ;;
esac

size_k=$((avail_k - reserve_k))
if [ "$size_k" -le 0 ]; then
  echo "::error::/mnt has only $((avail_k / 1024 / 1024))G available, below the $((reserve_k / 1024 / 1024))G reserved for the runner and build temp dirs; no room for a /nix image at all"
  df -h / /mnt
  exit 1
fi

if [ "$shape" = separate ]; then
  if [ "$size_k" -lt "$BASELINE_K" ]; then
    size_k=$BASELINE_K
  fi
else
  echo "::warning::/mnt shares the root filesystem on this runner; /nix image held to $((size_k / 1024 / 1024))G ($((avail_k / 1024 / 1024))G avail, $((reserve_k / 1024 / 1024))G reserved) so it cannot exhaust root"
fi

if [ "$size_k" -lt "$ADVISORY_K" ]; then
  echo "::warning::/nix image is only $((size_k / 1024 / 1024))G; recent closures have needed more, so expect ENOSPC inside the loopback"
fi

echo "/mnt avail ${avail_k}K; sizing /nix image at ${size_k}K (${shape} /mnt)"
sudo truncate -s "${size_k}K" /mnt/nix.img
sudo mkfs.ext4 -F -E lazy_itable_init=1,lazy_journal_init=1 /mnt/nix.img
sudo mkdir -p /nix
sudo mount -o loop,noatime /mnt/nix.img /nix
# mke2fs's root-only lost+found makes a non-root tar of /nix fail, so
# cache-nix-action never saves the store. A failed rmdir warns but does not
# fail the step: a lost cache costs time, not correctness.
if ! sudo rmdir /nix/lost+found 2>/dev/null; then
  # Workflow-command annotations are read from stdout only.
  echo "::warning::could not rmdir /nix/lost+found; cache-nix-action tar may fail"
  sudo ls -la /nix/lost+found >&2 || true
fi
df -h /nix
