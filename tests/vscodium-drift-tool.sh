set -euo pipefail

# The assertions shell out to the wrapper, so `--tool` names the deployed
# binary. $HOME is set because tempfile honours TMPDIR, not HOME, but a
# stray HOME lookup in a future assertion should not reach the builder's.
export HOME=$PWD/home
mkdir -p "$HOME"

python3 @vscodium_drift_tool_assertions_py@ \
  @driftTool@/bin/vscodium-drift-tool 2>&1 | tee result.log

# `pipefail` already fails the build on a non-zero runner, and the runner
# exits non-zero on any FAIL. These two are the belt to that braces, for
# the one shape neither catches: a runner that exits 0 without having
# tested anything. Verified by pointing the assertions at a do-nothing
# stub -- it dies on the first missing report instead of passing.
if grep -q '^FAIL ' result.log; then
  echo "a case failed" >&2
  exit 1
fi
grep -qx 'all green' result.log || {
  echo "the assertion runner did not reach its verdict" >&2
  exit 1
}

touch $out
