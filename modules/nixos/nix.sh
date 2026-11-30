set -euo pipefail

real_nix=@package_nix@
coordinate=0
previous=""
for argument in "$@"; do
  case "$argument" in
    build|eval)
      coordinate=1
      ;;
    check)
      if [ "$previous" = "flake" ]; then
        coordinate=1
      fi
      ;;
    # The feature-VM launcher takes the lock itself, and only for the
    # VM's lifetime: its control commands (run, apply, status, down)
    # must not queue behind the very VM they drive.
    *#feature-vm|*#feature-vm-headful|*#feature-vm-screencap)
      coordinate=0
      break
      ;;
  esac
  previous="$argument"
done

if [ "$coordinate" -eq 0 ] || [ "${NIX_MEMORY_COORDINATION_HELD:-}" = "1" ]; then
  exec "$real_nix" "$@"
fi

runtime_dir="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [ -S "$runtime_dir/bus" ]; then
  exec @memoryRunner@/bin/nix-memory-run -- \
    systemd-run --user --scope --quiet --collect \
    --unit="nix-memory-$PPID-$$" \
    --slice=ram-heavy.slice \
    --property=OOMPolicy=kill \
    -- "$real_nix" "$@"
fi

echo "nix: coordinated without user scope (no bus at $runtime_dir/bus)" >&2
exec @memoryRunner@/bin/nix-memory-run -- "$real_nix" "$@"
