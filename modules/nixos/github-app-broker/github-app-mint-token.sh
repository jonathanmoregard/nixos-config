refuse() {
  printf 'refused: %s\n' "$1"
  echo "github-app-mint-token: refused: $1" >&2
  exit 1
}
@common@

read_request 128
[[ "$line" =~ ^($id)\ ($id)(\ ($id))?$ ]] \
  || refuse "request must be: <app_id> <installation_id> [<repo_id>]"
app_id="${BASH_REMATCH[1]}"
installation_id="${BASH_REMATCH[2]}"
repo_id="${BASH_REMATCH[4]}"

require_app_id "$app_id"
sign_jwt "$app_id"
require_allowed_owner "$installation_id"
# Each capped permission the installation holds, at the lower of the
# two levels; one it does not hold is left out.
permissions=$(jq -c --argjson cap @permissionsJson@ '
  (.permissions // {}) as $held
  | $cap | with_entries(
      select($held[.key] != null)
      | .value = (if .value == "write" and ($held[.key] == "write" or $held[.key] == "admin")
                  then "write" else "read" end))
' <<< "$installation" 2>/dev/null) || refuse "GitHub named no permissions for installation $installation_id"
[ "$permissions" != '{}' ] || refuse "installation $installation_id holds none of the permitted permissions"
body="{\"permissions\":$permissions}"
[ -z "$repo_id" ] || body="{\"permissions\":$permissions,\"repository_ids\":[$repo_id]}"
github POST "/app/installations/$installation_id/access_tokens" -d "$body"
if ! what=$(github_failure "mint for installation $installation_id"); then
  echo "github-app-mint-token: $what" >&2
  printf 'error: %s\n' "$what"
  exit 1
fi
# The body is not repeated: it may hold a token fragment.
if ! jq -e '.token | strings | length > 0' <<< "$gh_body" >/dev/null 2>&1; then
  what="GitHub answered HTTP $gh_status for installation $installation_id without a readable token"
  echo "github-app-mint-token: $what" >&2
  printf 'error: %s\n' "$what"
  exit 1
fi
response=$(jq -c . <<< "$gh_body")
echo "github-app-mint-token: minted for installation $installation_id${repo_id:+ repo $repo_id}" >&2
printf '%s\n' "$response"
