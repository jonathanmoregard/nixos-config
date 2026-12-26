die() {
  echo "github-app-mcp-server: $*" >&2
  exit 1
}

[ -n "${HOME:-}" ] || die "HOME is unset; cannot locate GitHub App config"

requested_owner=""
if [[ "${1:-}" == --owner=* ]]; then
  die "--owner must use the form --owner <login>"
fi
if [ "${1:-}" = --owner ]; then
  [ "$#" -ge 2 ] && [ -n "$2" ] \
    || die "--owner requires a non-empty <login>"
  requested_owner="${2,,}"
  [[ "$requested_owner" =~ ^[a-z0-9][a-z0-9-]*$ ]] \
    || die "invalid --owner login '$2'; expected ^[a-z0-9][a-z0-9-]*$"
  shift 2
fi
for arg in "$@"; do
  case "$arg" in
    --owner | --owner=*)
      die "--owner <login> must be the first two arguments"
      ;;
  esac
  if [[ "$arg" =~ [[:space:]] ]]; then
    die "argument '$arg' contains whitespace; the broker takes one word per argument"
  fi
done

listing=$(@installations@/bin/github-app-installations "$HOME/.config/github-app/config") \
  || exit 1
selected=""
while read -r app_id installation_id owner; do
  if [ "${owner:-}" = "$requested_owner" ]; then
    selected="$app_id $installation_id"
    break
  fi
done <<< "$listing"
[ -n "$selected" ] \
  || die "owner '$requested_owner' is not listed in ORG_INSTALLATIONS; refusing personal installation fallback"

exec @relayBin@/bin/github-app-mcp-relay "$selected${*:+ $*}"
