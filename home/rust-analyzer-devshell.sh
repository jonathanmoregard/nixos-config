# Both pins are overridable for the same reason: a harness has to
# displace them to observe anything (the SWEEP_GH_BIN pattern in
# home/worktree-sweep-script.nix). nix is named rather than absolute so
# PATH resolves the pinned copy above.
server="${RA_DEVSHELL_SERVER_BIN:-@server@/bin/rust-analyzer}"
nix_bin="${RA_DEVSHELL_NIX_BIN:-nix}"

# Capability probe (see 3): answer it without touching a flake.
if [ "$#" -eq 1 ]; then
  case "$1" in
    --version | --help | -h) exec "$server" "$@" ;;
  esac
fi

# The extension spawns the server with the workspace folder as its
# working directory. Walk up from there: opening a single crate rather
# than the workspace root is ordinary, and the flake is at the root.
root=$PWD
while [ "$root" != / ] && [ ! -e "$root/flake.nix" ]; do
  root=$(dirname "$root")
done

if [ ! -e "$root/flake.nix" ]; then
  echo "rust-analyzer-devshell: route=plain (no flake.nix above $PWD)" >&2
  exec "$server" "$@"
fi

# The directory the editor gave us, handed back to the server below.
workspace=$PWD
cd "$root" || {
  echo "rust-analyzer-devshell: route=plain (cannot enter $root)" >&2
  exec "$server" "$@"
}

# The probe's own diagnosis is the only thing that explains a degraded
# session: without it the editor just reports `linker cc not found`
# again, with nothing pointing at the flake that failed to evaluate.
if ! probe_err=$("$nix_bin" develop --quiet "$root" --command true 2>&1 >/dev/null); then
  echo "rust-analyzer-devshell: route=plain ($root devShell would not start)" >&2
  # Truncated without a pipeline, on purpose. A `| head -20` consumer
  # closes the pipe after 20 lines, and a nix evaluation trace easily
  # exceeds the 64 KiB pipe buffer — writing into that closed pipe
  # raised SIGPIPE, errexit+pipefail turned it into the wrapper's exit
  # status, and the server this branch exists to start never started
  # (exit 141). The diagnostic must never be able to cost the editor
  # its language server.
  if [ -n "$probe_err" ]; then
    mapfile -t -n 20 probe_lines <<<"$probe_err"
    printf 'rust-analyzer-devshell:   %s\n' "${probe_lines[@]}" >&2
  fi
  exec "$server" "$@"
fi

echo "rust-analyzer-devshell: route=devshell ($root)" >&2

# fd 3 carries the LSP stream past the shellHook (see 1). The inner
# shell returns to the workspace directory, restores stdout and closes
# the spare before the server inherits anything.
exec 3>&1 1>&2
# shellcheck disable=SC2016 # $0/$@ are for the inner shell, not this one
exec "$nix_bin" develop --quiet "$root" --command bash -c '
  cd "$1" || echo "rust-analyzer-devshell: could not return to $1" >&2
  shift
  exec 1>&3 3>&-
  exec "$0" "$@"
' "$server" "$workspace" "$@"
