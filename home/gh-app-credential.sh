# git credential helper protocol: `get` answers, `store`/`erase` are
# no-ops (the token is rotated by gh-token.service, never by git).
if [ "${1:-}" != get ]; then
  cat >/dev/null || true
  exit 0
fi
protocol=""
host=""
path=""
while IFS= read -r line || [ -n "$line" ]; do
  [ -z "$line" ] && break
  case "$line" in
    protocol=*) protocol="${line#protocol=}" ;;
    host=*) host="${line#host=}" ;;
    path=*) path="${line#path=}" ;;
  esac
done
# Only github.com over https gets the token; anything else gets silence,
# which lets git try its next helper or fail on its own.
if [ "$protocol" != https ] || [ "$host" != github.com ]; then
  exit 0
fi
@tokenLib@
# path= (credential.useHttpPath) is OWNER/NAME.git; its first segment
# picks the owner. No path, or one without OWNER/: the personal token.
owner=""
case "$path" in
  ?*/*) owner=$(normalize_owner "${path%%/*}") || owner="" ;;
esac
if ! load_token "$(token_file_for_owner "$owner")"; then
  echo "gh-app-credential: $host_token_error" >&2
  # quit=1 stops git from consulting any later helper or prompting:
  # fail closed instead of falling through to another credential.
  echo "quit=1"
  exit 1
fi
printf 'username=x-access-token\npassword=%s\n' "$host_token"
