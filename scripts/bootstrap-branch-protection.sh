#!/usr/bin/env bash
# Sets legacy Branch Protection on origin/main (free on private repos; Rulesets
# are paid-only).
#
# enforce_admins=false: jonathan (admin) opens most PRs, and a failed check
# should mean something is broken, not a gate waiting. No required reviews: the
# required status checks are the gate. Merges stay a UI click: `gh pr merge` is
# denied at the safe-bash MCP layer.
#
# Env: GH_TOKEN (classic PAT, `repo` scope). Arg: "evaluate" prints the config
# (branch protection has no dry-run), "active" PUTs it.

set -euo pipefail

REPO="${REPO:-jonathanmoregard/nixos-config}"
BRANCH="${BRANCH:-main}"
MODE="${1:-evaluate}"

if [ "$MODE" != "evaluate" ] && [ "$MODE" != "active" ]; then
  echo "usage: $0 evaluate|active" >&2
  exit 2
fi

: "${GH_TOKEN:?GH_TOKEN must be set (classic PAT with 'repo' scope)}"

# Names must match the checks ci.yml and gate.yml emit. strict: false: a PR
# need not be up to date with main, which keeps auto-merge fast.
read -r -d '' BODY <<'JSON' || true
{
  "required_status_checks": {
    "strict": false,
    "contexts": [
      "verify fork-guards",
      "flake check (eval)",
      "build tuxedo toplevel",
      "vm-minimal"
    ]
  },
  "enforce_admins": false,
  "required_pull_request_reviews": null,
  "restrictions": null,
  "allow_force_pushes": false,
  "allow_deletions": false,
  "required_linear_history": false,
  "required_conversation_resolution": false,
  "block_creations": false,
  "lock_branch": false,
  "allow_fork_syncing": false
}
JSON

if [ "$MODE" = "evaluate" ]; then
  echo "Would PUT to /repos/$REPO/branches/$BRANCH/protection:"
  echo "$BODY" | jq .
  echo ""
  echo "Run with 'active' to apply."
  exit 0
fi

echo "PUT /repos/$REPO/branches/$BRANCH/protection"
response=$(curl -fsS -X PUT \
  -H "Accept: application/vnd.github+json" \
  -H "Authorization: Bearer $GH_TOKEN" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  "https://api.github.com/repos/$REPO/branches/$BRANCH/protection" \
  -d "$BODY")

echo "$response" | jq '{url, required_status_checks, enforce_admins, required_pull_request_reviews, allow_force_pushes, allow_deletions}'
echo ""
echo "Branch protection applied. To inspect:"
echo "  curl -H 'Authorization: Bearer \$GH_TOKEN' https://api.github.com/repos/$REPO/branches/$BRANCH/protection | jq ."
echo "To remove (emergency):"
echo "  curl -X DELETE -H 'Authorization: Bearer \$GH_TOKEN' https://api.github.com/repos/$REPO/branches/$BRANCH/protection"
