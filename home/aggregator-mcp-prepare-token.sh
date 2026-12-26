set -euo pipefail
token_file="$RUNTIME_DIRECTORY/token"
if [ -s "$token_file" ]; then
  chmod 0600 "$token_file"
  exit 0
fi

umask 077
token_tmp=$(mktemp "$RUNTIME_DIRECTORY/.token.XXXXXX")
trap 'rm -f "$token_tmp"' EXIT
head -c 32 /dev/urandom | base64 > "$token_tmp"
chmod 0600 "$token_tmp"
mv -f "$token_tmp" "$token_file"
trap - EXIT
