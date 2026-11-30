set -euo pipefail
umask 077

refuse() {
  echo "klaffat-local-google: $1 — refusing" >&2
  exit 2
}

cleanup() {
  if [ -n "${plaintext:-}" ]; then
    rm -f -- "$plaintext"
  fi
  if [ -n "${environment_tmp:-}" ]; then
    rm -f -- "$environment_tmp"
  fi
}
trap cleanup EXIT

# Never let a failed restart leave the previous credential file as an
# apparently current artifact.
rm -f -- @google_env@

selector=@selectionFile@
[ -f "$selector" ] && [ ! -L "$selector" ] \
  || refuse "selection file is missing or not a regular file"
mapfile -t selections < "$selector"
[ "${#selections[@]}" -eq 1 ] && [ -n "${selections[0]}" ] \
  || refuse "selection file must contain exactly one path"

worktree=$(readlink -e -- "${selections[0]}") \
  || refuse "selected worktree does not exist"
worktree_root=$(readlink -e -- @worktreeRoot@) \
  || refuse "configured worktree root does not exist"
relative="${worktree#"$worktree_root"/}"
case "$worktree" in
  "$worktree_root"/klaffat-*) ;;
  *) refuse "selected path is outside the Klaffat worktree root" ;;
esac
[[ "$relative" != */* ]] \
  || refuse "selected worktree must be an immediate child of the worktree root"

binary="$worktree/@expectedBinary@"
static="$worktree/@expectedStatic@"
kek="$worktree/@expectedKek@"
encrypted="$worktree/@encryptedEnvironmentRelativePath@"
public_config="$worktree/@publicConfigRelativePath@"

[ -f "$binary" ] && [ ! -L "$binary" ] && [ -x "$binary" ] \
  || refuse "the expected Klaffat binary is missing, linked, or not executable"
[ "$(stat -c %U -- "$binary")" = @operator@ ] \
  || refuse "the Klaffat binary is not owned by @operator2@"
[ -d "$static" ] && [ ! -L "$static" ] \
  || refuse "the Klaffat static directory is missing or linked"
if find -H "$static" -mindepth 1 \
    \( -type l -o \( ! -type f -a ! -type d \) \) -print -quit \
    | grep -q .; then
  refuse "the Klaffat static directory contains a link or special file"
fi
[ -f "$kek" ] && [ ! -L "$kek" ] \
  || refuse "the Klaffat development KEK is missing or linked"
[ -f "$encrypted" ] && [ ! -L "$encrypted" ] \
  || refuse "the encrypted Klaffat environment is missing or linked"
[ -f "$public_config" ] && [ ! -L "$public_config" ] \
  || refuse "the Klaffat public configuration is missing or linked"
[ -r @identityFile@ ] \
  || refuse "the host age identity is unavailable"

rm -rf -- @preparedDir@
install -d -m 0555 -o root -g root @preparedDir@
cp --no-dereference --preserve=mode,ownership -- "$binary" \
  @preparedDir_klaffat@
[ -f @preparedDir_klaffat@ ] \
  && [ ! -L @preparedDir_klaffat@ ] \
  && [ "$(stat -c %U -- @preparedDir_klaffat@)" = @operator@ ] \
  || refuse "the copied Klaffat binary changed type or owner during preparation"
chown root:root @preparedDir_klaffat@
chmod 0555 @preparedDir_klaffat@
cp -a --no-preserve=ownership -- "$static" @preparedDir_static@
if find -H @preparedDir_static@ -mindepth 1 \
    \( -type l -o \( ! -type f -a ! -type d \) \) -print -quit \
    | grep -q .; then
  refuse "the prepared static directory contains a link or special file"
fi
chown -R root:root @preparedDir_static@
find @preparedDir_static@ -type d -exec chmod 0555 {} +
find @preparedDir_static@ -type f -exec chmod 0444 {} +
cp --no-dereference --preserve=mode,ownership -- "$kek" \
  @preparedDir_kek@
[ -f @preparedDir_kek@ ] \
  && [ ! -L @preparedDir_kek@ ] \
  || refuse "the copied Klaffat development KEK changed type during preparation"
chown @serviceUser@:@serviceUser@ \
  @preparedDir_kek@
chmod 0400 @preparedDir_kek@

encrypted_copy=@env_age@
cp --no-dereference --preserve=mode,ownership -- "$encrypted" "$encrypted_copy"
[ -f "$encrypted_copy" ] && [ ! -L "$encrypted_copy" ] \
  || refuse "the copied encrypted environment changed type during preparation"
chown root:root "$encrypted_copy"
chmod 0400 "$encrypted_copy"

plaintext=$(mktemp @decrypted_XXXXXX@)
if ! timeout --signal=KILL @decryptTimeoutSeconds@ \
    @decryptProgram@ --decrypt \
    --identity @identityFile@ -- "$encrypted_copy" \
    > "$plaintext" 2>/dev/null; then
  refuse "the encrypted Klaffat environment could not be decrypted"
fi

environment_tmp=$(mktemp @env_XXXXXX@)
if ! python3 @extractGoogleEnvironment@ "$plaintext" "$public_config" "$environment_tmp" 2>/dev/null; then
  refuse "the decrypted environment does not contain valid OAuth client pairs"
fi
chown root:root "$environment_tmp"
chmod 0400 "$environment_tmp"
mv -f -- "$environment_tmp" @google_env@
environment_tmp=""
rm -f -- "$plaintext"
plaintext=""

printf '%s\n' "$worktree" > @preparedDir_worktree@
chmod 0444 @preparedDir_worktree@
