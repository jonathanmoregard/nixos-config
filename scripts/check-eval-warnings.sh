#!/usr/bin/env bash
# Runs `nix flake check` and fails on eval-time lib.warn / lib.warnIf output,
# which otherwise scrolls past without failing anything. Accepted warnings go
# in scripts/eval-warnings-allowlist.txt, one extended regex per line, each
# with a comment saying why.
set -uo pipefail

cd "$(dirname "$0")/.."
ALLOWLIST=scripts/eval-warnings-allowlist.txt
STDERR_FILE=$(mktemp)
trap 'rm -f "$STDERR_FILE"' EXIT

# Plain redirection, not tee, so the file is complete before grep; stderr is
# replayed so the CI log still shows it.
nix flake check --no-build --all-systems 2>"$STDERR_FILE"
rc=$?
cat "$STDERR_FILE" >&2
# A hard eval error outranks warning policing.
[ "$rc" -ne 0 ] && exit "$rc"

# lib.warn/warnIf print "evaluation warning:" on current nix and
# "trace: warning:" on older ones. The CLI's own notices ("warning: Git tree
# ... is dirty") carry neither prefix and are not policed.
warnings=$(grep -E '^(evaluation warning:|trace: warning:)' "$STDERR_FILE" | sort -u || true)
if [ -z "$warnings" ]; then
  echo "eval-warnings: none"
  exit 0
fi

if [ -s "$ALLOWLIST" ]; then
  patterns=$(grep -Ev '^[[:space:]]*(#|$)' "$ALLOWLIST" || true)
  if [ -n "$patterns" ]; then
    warnings=$(printf '%s\n' "$warnings" \
      | grep -Evf <(printf '%s\n' "$patterns") || true)
  fi
fi
if [ -z "$warnings" ]; then
  echo "eval-warnings: allowlisted only"
  exit 0
fi

{
  echo
  echo "eval-warnings: FAIL — unallowlisted eval-time warnings:"
  printf '%s\n' "$warnings"
  echo
  echo "Fix the warning at its source, or add a justified pattern to $ALLOWLIST."
} >&2
exit 1
