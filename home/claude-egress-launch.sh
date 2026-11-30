bin="$(command -v claude || true)"
if [ -z "$bin" ]; then
  echo "claude-egress: no 'claude' binary on PATH" >&2
  exit 127
fi

runner="$(command -v systemd-run || true)"
nop="$(command -v true || true)"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

if [ -z "$runner" ] || [ ! -S "$XDG_RUNTIME_DIR/bus" ]; then
  echo "claude-egress: UNOBSERVED (no systemd-run, or no user bus at $XDG_RUNTIME_DIR/bus)" >&2
  exec "$bin" "$@"
fi

if [ -n "$nop" ] \
   && ! "$runner" --user --scope --quiet --slice=claude-egress.slice -- "$nop" >/dev/null 2>&1; then
  echo "claude-egress: UNOBSERVED (a scope in claude-egress.slice would not start)" >&2
  exec "$bin" "$@"
fi

exec "$runner" --user --scope --quiet --slice=claude-egress.slice -- "$bin" "$@"
