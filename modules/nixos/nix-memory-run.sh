set -euo pipefail

nonblock=0
if [ "${1:-}" = "--nonblock" ]; then
  nonblock=1
  shift
fi
if [ "${1:-}" != "--" ]; then
  echo "usage: nix-memory-run [--nonblock] -- command [args...]" >&2
  exit 2
fi
shift
if [ "$#" -eq 0 ]; then
  echo "nix-memory-run: command is required after --" >&2
  exit 2
fi

# A coordinated parent (feature-VM launcher, nixos-rebuild) may call Nix
# again. Re-locking here would deadlock on our own open-file-description.
if [ "${NIX_MEMORY_COORDINATION_HELD:-}" = "1" ]; then
  exec "$@"
fi

lock_dir=@coordinationDir@
lock_path=@lockPath@
if [ ! -d "$lock_dir" ]; then
  if [ "$(id -u)" -eq 0 ]; then
    echo "nix-memory-run: coordination directory missing; deploy tmpfiles first" >&2
    exit 1
  fi
  install -d -m 0700 "$lock_dir"
fi
if [ ! -e "$lock_path" ]; then
  if [ "$(id -u)" -eq 0 ]; then
    echo "nix-memory-run: coordination lock missing; deploy tmpfiles first" >&2
    exit 1
  fi
  umask 077
  : > "$lock_path"
fi

# Read-only open: flock(2) needs no write access, and `>` would
# O_TRUNC whatever the path resolves to. The directory is
# jonathan's (not sticky, so protected_symlinks does not apply),
# so a symlink planted at `lock` would make root's deploy truncate
# the link target. `<` neither truncates nor writes.
exec {memory_lock_fd}<"$lock_path"
if [ "$nonblock" -eq 1 ]; then
  if ! flock -n "$memory_lock_fd"; then
    echo "nix-memory-run: memory-heavy job active; deferred" >&2
    exit 75
  fi
elif ! flock -n "$memory_lock_fd"; then
  echo "nix-memory-run: waiting for active memory-heavy job" >&2
  flock "$memory_lock_fd"
fi

export NIX_MEMORY_COORDINATION_HELD=1
exec "$@"
