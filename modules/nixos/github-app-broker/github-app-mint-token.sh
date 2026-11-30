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
if ! response=$(github POST "/app/installations/$installation_id/access_tokens" -d "$body"); then
  echo "github-app-mint-token: GitHub refused installation $installation_id: $response" >&2
  printf 'error: GitHub refused installation %s: %s\n' "$installation_id" "$response"
  exit 1
fi
echo "github-app-mint-token: minted for installation $installation_id${repo_id:+ repo $repo_id}" >&2
printf '%s\n' "$response"
