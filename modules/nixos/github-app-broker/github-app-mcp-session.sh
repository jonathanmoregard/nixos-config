refuse() {
  echo "github-app-mcp-session: refused: $1" >&2
  exit 1
}
@common@

read_request 4096
[[ "$line" =~ ^($id)\ ($id)((\ [[:graph:]]+)*)$ ]] \
  || refuse "header must be: <app_id> <installation_id> [args...]"
app_id="${BASH_REMATCH[1]}"
installation_id="${BASH_REMATCH[2]}"
args=()
IFS=' ' read -r -a args <<< "${BASH_REMATCH[3]}"

# The allowlist: which tools the session offers, and nothing else. A
# flag that could point the key-holding server at another host, write
# files or log traffic is refused by not being here.
i=0
while [ "$i" -lt "${#args[@]}" ]; do
  flag="${args[$i]}"
  case "$flag" in
    --toolsets | --tools | --exclude-tools)
      i=$((i + 1))
      [[ "${args[$i]:-}" =~ ^[a-z0-9][a-z0-9_,-]*$ ]] \
        || refuse "value for $flag is not allowed"
      ;;
    --read-only | --lockdown-mode) ;;
    *)
      # Name a flag-shaped argument; never echo anything else.
      [[ "$flag" =~ ^--?[a-z][a-z-]{0,40}$ ]] && refuse "argument $flag is not allowed"
      refuse "argument is not allowed"
      ;;
  esac
  i=$((i + 1))
done

# Lockdown is not the client's to drop: content from users without
# push access (the usual prompt-injection carrier) stays hidden.
lockdown=(--lockdown-mode)
for flag in "${args[@]}"; do
  [ "$flag" != --lockdown-mode ] || lockdown=()
done

require_app_id "$app_id"
sign_jwt "$app_id"
require_allowed_owner "$installation_id"
exec @githubMcpServer@/bin/github-mcp-server stdio \
  --app-id "$app_id" \
  --app-installation-id "$installation_id" \
  --app-private-key-path "$key" \
  "${args[@]}" "${lockdown[@]}"
