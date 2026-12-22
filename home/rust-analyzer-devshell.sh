# Both pins are overridable so a harness can displace them. nix is named, not
# absolute, so PATH resolves the pinned copy.
server="${RA_DEVSHELL_SERVER_BIN:-@server@/bin/rust-analyzer}"
nix_bin="${RA_DEVSHELL_NIX_BIN:-nix}"

# Capability probe (constraint 3 in rust-analyzer-devshell.nix): answer it
# without touching a flake.
if [ "$#" -eq 1 ]; then
  case "$1" in
    --version | --help | -h) exec "$server" "$@" ;;
  esac
fi

# The extension starts the server in the workspace folder, which may be a crate
# below the flake root.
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

# The probe's diagnosis is the only thing that explains a degraded session;
# without it the editor just reports `linker cc not found` again.
if ! probe_err=$("$nix_bin" develop --quiet "$root" --command true 2>&1 >/dev/null); then
  echo "rust-analyzer-devshell: route=plain ($root devShell would not start)" >&2
  # Truncated without a pipeline: `| head` closes the pipe early, a long nix
  # trace then raises SIGPIPE, pipefail makes that the exit status, and the
  # server never starts.
  if [ -n "$probe_err" ]; then
    mapfile -t -n 20 probe_lines <<<"$probe_err"
    printf 'rust-analyzer-devshell:   %s\n' "${probe_lines[@]}" >&2
  fi
  exec "$server" "$@"
fi

echo "rust-analyzer-devshell: route=devshell ($root)" >&2

# fd 3 carries the LSP stream past the shellHook (constraint 1 in
# rust-analyzer-devshell.nix). The inner shell returns to the workspace
# directory, restores stdout and closes the spare before the server inherits
# anything.
exec 3>&1 1>&2
# shellcheck disable=SC2016 # $0/$@ are for the inner shell, not this one
exec "$nix_bin" develop --quiet "$root" --command bash -c '
  cd "$1" || echo "rust-analyzer-devshell: could not return to $1" >&2
  shift
  exec 1>&3 3>&-
  exec "$0" "$@"
' "$server" "$workspace" "$@"
