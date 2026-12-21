#!/usr/bin/env bash
# scripts/automerge-bot-pr.sh <pr-number> — the updater workflows' merge step.
#
# Turns on auto-merge for a bump PR the updater App opened. The App skips
# owner review, so this refuses unless the PR's branch is one only the App
# can write: a bot/* name AND a live ruleset `update` rule on it. The name
# alone is not enough, because disabling the 'bot branches' ruleset would
# let anyone's push ride the App's merge.
#
# A bump PR that stays open (red CI, a merge conflict) would otherwise go
# unnoticed, since the daily run that refreshes it is green. Past
# STALE_DAYS the run fails, so the failed scheduled run is the alert.
set -euo pipefail

pr="$1"
repo="${GITHUB_REPOSITORY:?}"
stale_days="${STALE_DAYS:-3}"

# Rulesets match by branch name only, so a fork's bot/* head would pass the
# ruleset check while its owner can push to it.
read -r head cross < <(gh pr view "$pr" -R "$repo" --json headRefName,isCrossRepository --jq '"\(.headRefName) \(.isCrossRepository)"')
if [[ "$cross" != false ]]; then
  echo "::error::refusing auto-merge: PR #$pr comes from another repository"
  exit 1
fi
if [[ "$head" != bot/* ]]; then
  echo "::error::refusing auto-merge: PR #$pr is not on a bot/ branch"
  exit 1
fi
if ! gh api "repos/$repo/rules/branches/$head" --jq '[.[].type] | index("update") != null' | grep -qx true; then
  echo "::error::refusing auto-merge: no ruleset restricts pushes to $head"
  exit 1
fi

gh pr merge "$pr" --auto --squash -R "$repo"

created="$(gh pr view "$pr" -R "$repo" --json createdAt --jq .createdAt)"
age_days=$(( ($(date -u +%s) - $(date -u -d "$created" +%s)) / 86400 ))
if (( age_days > stale_days )); then
  echo "::error::PR #$pr has been open $age_days days without merging; look at its checks, then its merge state"
  exit 1
fi
