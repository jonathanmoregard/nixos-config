set -euo pipefail

fail() { echo "FAIL: $*" >&2; exit 1; }

[ "$deployedMenuExec" = "@launcher@/bin/beeper %U" ] \
  || fail "the menu entry runs $deployedMenuExec, not the launcher under test"
grep -qxF "Exec=@launcher@/bin/beeper" <<<"$deployedAutostart" \
  || fail "the autostart entry does not run the launcher under test"

export HOME=$PWD/home
dir=$HOME/.local/share/beeper
img=$dir/Beeper.AppImage
icon=$dir/icon.png
export CALLS=$PWD/calls
mkdir -p "$dir"

# The stand-in image. With --appimage-extract PATTERN it writes
# squashfs-root/PATTERN under the current directory, as the real runtime
# does, holding $FAKE_ICON, or fails when FAKE_EXTRACT_FAILS is set. Any
# other call records its arguments and NIX_LD_LIBRARY_PATH.
cat > "$img" <<'EOF'
#!@runtimeShell@
if [ "${1:-}" = --appimage-extract ]; then
  echo extract >> "$CALLS"
  [ -z "${FAKE_EXTRACT_FAILS:-}" ] || exit 1
  mkdir -p "squashfs-root/${2%/*}"
  echo "$FAKE_ICON" > "squashfs-root/$2"
  exit 0
fi
echo "run $*" >> "$CALLS"
echo "libs ${NIX_LD_LIBRARY_PATH-unset}" >> "$CALLS"
EOF
chmod +x "$img"

launch() {
  : > "$CALLS"
  beeper "$@" 2> "$PWD/stderr"
}

no_leftovers() {
  [ -z "$(find "$dir" -name '.icon.*')" ] || fail "$1: a temporary icon directory was left behind"
}

# A first start takes the icon, stamped with the image's mtime, and runs
# the image with its arguments and the extra libraries ahead of nix-ld's own.
touch -d @2000 "$img"
FAKE_ICON=v1 NIX_LD_LIBRARY_PATH=/prev launch --flag beeper://x
grep -qx extract "$CALLS" || fail "first start: icon not extracted"
[ "$(cat "$icon")" = v1 ] || fail "first start: icon is not the image's"
[ "$(stat -c %Y "$icon")" = 2000 ] || fail "first start: icon does not carry the image's mtime"
grep -qx "run --flag beeper://x" "$CALLS" || fail "first start: arguments not passed: $(cat "$CALLS")"
libs=$(sed -n 's/^libs //p' "$CALLS")
case "$libs" in
  /nix/store/*-beeper-appimage-libs/lib:/prev) ;;
  *) fail "first start: NIX_LD_LIBRARY_PATH is $libs" ;;
esac
# The library Beeper failed on without the launcher.
[ -e "${libs%%:*}/libglib-2.0.so.0" ] || fail "the library directory has no libglib-2.0.so.0"
no_leftovers "first start"

# Up to date: no extraction, and no stray separator without nix-ld's own list.
FAKE_ICON=unused launch
grep -qx extract "$CALLS" && fail "current icon: extracted again"
[ "$(cat "$icon")" = v1 ] || fail "current icon: changed"
grep -qx "libs ${libs%%:*}" "$CALLS" || fail "unset NIX_LD_LIBRARY_PATH: $(cat "$CALLS")"

# A self-update replaced the image: the icon follows it.
touch -d @3000 "$img"
FAKE_ICON=v2 launch
[ "$(cat "$icon")" = v2 ] || fail "updated image: icon not refreshed"
no_leftovers "updated image"

# Negative control: the extraction fails. Beeper still starts, the old icon
# stays, and the failure is reported.
touch -d @4000 "$img"
FAKE_EXTRACT_FAILS=1 FAKE_ICON=v3 launch
grep -q '^run' "$CALLS" || fail "failed extraction: Beeper did not start"
[ "$(cat "$icon")" = v2 ] || fail "failed extraction: old icon not kept"
grep -q 'could not take the icon' "$PWD/stderr" || fail "failed extraction: not reported"
no_leftovers "failed extraction"

echo "beeper-launch contract: ok"
touch "$out"
