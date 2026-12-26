set -euo pipefail
live_home="$1"
source_home="$2"
staged_home="$3"
repo="$4"
sandbox_repo=/tmp/ai-client-config-repo
sandbox_claude=/tmp/ai-client-config-claude
sandbox_repos=/tmp/ai-client-config-repos

mkdir -p "$sandbox_repo" "$sandbox_claude"
@util_linux@/bin/mount --bind "$repo" "$sandbox_repo"
@util_linux@/bin/mount --bind "$source_home/.claude" "$sandbox_claude"
@util_linux@/bin/mount -o remount,bind,ro "$sandbox_claude"

has_repos=0
if [ -d "$source_home/Repos" ]; then
  mkdir -p "$sandbox_repos"
  @util_linux@/bin/mount --bind "$source_home/Repos" "$sandbox_repos"
  @util_linux@/bin/mount -o remount,bind,ro "$sandbox_repos"
  has_repos=1
fi

@util_linux@/bin/mount --bind "$staged_home" "$live_home"
mkdir -p "$live_home/.claude"
@util_linux@/bin/mount --bind "$sandbox_claude" "$live_home/.claude"
@util_linux@/bin/mount -o remount,bind,ro "$live_home/.claude"
if [ "$has_repos" -eq 1 ]; then
  mkdir -p "$live_home/Repos"
  @util_linux@/bin/mount --bind "$sandbox_repos" "$live_home/Repos"
  @util_linux@/bin/mount -o remount,bind,ro "$live_home/Repos"
fi

@util_linux@/bin/mount -t tmpfs -o mode=0700 \
  tmpfs "$XDG_RUNTIME_DIR"
@util_linux@/bin/mount -t tmpfs -o mode=0555 tmpfs /proc
@util_linux@/bin/mount -t sysfs sysfs /sys
cd "$sandbox_repo"
exec @util_linux@/bin/setpriv \
  --bounding-set=-all \
  --inh-caps=-all \
  --ambient-caps=-all \
  --no-new-privs \
  @python3@/bin/python3 -B codex/scripts/sync_codex.py
