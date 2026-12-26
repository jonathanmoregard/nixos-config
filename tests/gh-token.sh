set -euo pipefail
echo "gh-token $*" >> "$FAKE_DIR/gh-token.log"
[ "$1" = generate ] || exit 2; shift
while [ $# -gt 0 ]; do
  case "$1" in
    --app-id) app=$2; shift 2 ;;
    --installation-id) inst=$2; shift 2 ;;
    --key) key=$2; shift 2 ;;
    --token-only) shift ;;
    *) echo "fake gh-token: unexpected $1" >&2; exit 2 ;;
  esac
done
if [ "$app" != 4242 ] || ! cmp -s "$key" "$FAKE_DIR/app-key"; then
  echo "Error: could not create token: 401 A JSON web token could not be decoded" >&2; exit 1
fi
echo "ghs_fixture_$inst"
