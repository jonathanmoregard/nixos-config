#!/usr/bin/env bash
# Reclaims ~15 GB on / of a GitHub-hosted runner before mount-nix-loop.sh. The
# runner worker writes its diagnostic log to / during setup and can fail on a
# starved / before any step runs; moving /nix to /mnt does not help /.
# Scrubbing the unused preinstalled toolchains takes ~2-2.5 min (millions of
# small files), so it runs only when / is short. The /nix loop plus /tmp peak
# around 45-55 GB.

set -euo pipefail

echo "before:"
df -h /

min_free_gb=70
free_gb=$(df --output=avail -BG / | tail -1 | tr -dc '0-9')
if [ "$free_gb" -ge "$min_free_gb" ]; then
  echo "/ has ${free_gb}G free (>= ${min_free_gb}G); skipping cleanup"
  exit 0
fi
echo "/ has only ${free_gb}G free (< ${min_free_gb}G); cleaning up"

sudo rm -rf \
  /usr/share/dotnet \
  /usr/share/swift \
  /opt/ghc \
  /usr/local/.ghcup \
  /usr/local/lib/android \
  /usr/local/share/boost \
  /usr/local/share/powershell \
  /opt/hostedtoolcache/CodeQL \
  /opt/hostedtoolcache/PyPy \
  /opt/hostedtoolcache/Ruby \
  /opt/hostedtoolcache/go \
  /opt/microsoft \
  /opt/google \
  /var/cache/apt/archives \
  /var/lib/apt/lists \
  || true

# Docker's overlay store holds pre-pulled images nothing here uses; the daemon
# socket and /var/lib/docker are root-only.
sudo systemctl stop docker.service docker.socket 2>/dev/null || true
sudo rm -rf /var/lib/docker || true

echo "after:"
df -h /
