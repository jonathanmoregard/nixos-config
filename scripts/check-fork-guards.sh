#!/usr/bin/env bash
# Asserts each workflow in .github/workflows/ that triggers on `pull_request` or
# `pull_request_target` contains a fork-guard predicate: head.repo == base.repo,
# or the inverted one of a fork-handling job (close-fork-prs.yml). One match per
# file passes, so an unguarded sibling job is not caught.
# Runs in CI (ci.yml); a missing guard lets fork PRs spend CI minutes.

set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
WF_DIR="$REPO_ROOT/.github/workflows"

if [ ! -d "$WF_DIR" ]; then
  echo "no .github/workflows/ directory; nothing to check"
  exit 0
fi

GUARD_PATTERN='head\.repo\.full_name *==.*base\.repo\.full_name|head\.repo\.full_name *==.*github\.repository|head\.repo\.full_name *!=.*github\.repository'
# Only PR-event triggers: matching the top-level `on:` key would flag schedule
# and workflow_dispatch workflows too.
PR_TRIGGER_PATTERN='pull_request:|pull_request_target:'

errors=0

for wf in "$WF_DIR"/*.yml; do
  name=$(basename "$wf")

  if ! grep -qE "$PR_TRIGGER_PATTERN" "$wf"; then
    continue
  fi

  guard_hits=$(grep -cE "$GUARD_PATTERN" "$wf" || true)
  if [ "$guard_hits" -eq 0 ]; then
    echo "✗ $name: triggers on a PR event but has no fork-guard predicate"
    errors=$((errors + 1))
  fi
done

if [ "$errors" -gt 0 ]; then
  echo
  echo "$errors workflow(s) missing fork-guard. Add a job-level"
  echo "  if: github.event_name == 'push' || github.event.pull_request.head.repo.full_name == github.repository"
  echo "or, for fork-handling jobs, an inverted predicate."
  exit 1
fi

echo "✓ all PR-triggered workflows have a fork-guard"
