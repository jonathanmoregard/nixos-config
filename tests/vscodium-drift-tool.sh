set -euo pipefail

# $HOME is set so a stray HOME lookup cannot reach the builder's; tempfile
# honours TMPDIR, not HOME.
export HOME=$PWD/home
mkdir -p "$HOME"

python3 @vscodium_drift_tool_assertions_py@ \
  @driftTool@/bin/vscodium-drift-tool 2>&1 | tee result.log

# pipefail and the runner's own exit status catch a failing case; these
# checks catch a runner that exits 0 without having tested anything.
if grep -q '^FAIL ' result.log; then
  echo "a case failed" >&2
  exit 1
fi
grep -qx 'all green' result.log || {
  echo "the assertion runner did not reach its verdict" >&2
  exit 1
}

touch $out
