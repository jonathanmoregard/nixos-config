set -euo pipefail
if [ "$#" -ne 1 ]; then
  echo "klaffat-local-google-build: expected one worktree path" >&2
  exit 2
fi
worktree=$1
cd "$worktree"
export CARGO_TARGET_DIR="$worktree/target/local-google"
exec nix develop --command cargo build -p klaffat-web --features test-endpoints
