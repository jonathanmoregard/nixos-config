set -euo pipefail

fail() { echo "FAIL: $*" >&2; exit 1; }

[ "$deployedExecStart" = "@pruneScript@/bin/appimage-cache-prune" ] \
  || fail "the deployed unit runs $deployedExecStart, not the script under test"

export XDG_CACHE_HOME=$PWD/cache
cache=$XDG_CACHE_HOME/appimage-run

# extraction NAME DESKTOP-ENTRY BUILD-TIME [ROOT-SUBDIR]
extraction() {
  local root="$cache/$1${4:+/$4}"
  mkdir -p "$root"
  printf '[Desktop Entry]\n' > "$root/$2"
  touch -d "@$3" "$root/$2"
  printf 'payload\n' > "$root/AppRun"
}

extraction beeper-old beepertexts.desktop 1000
extraction beeper-new beepertexts.desktop 2000
extraction wispr-only wispr-flow.desktop 1500
extraction legacy-old legacy.desktop 1000 squashfs-root
extraction legacy-new legacy.desktop 2000 squashfs-root
extraction busy-old busy.desktop 1000
extraction busy-new busy.desktop 2000
mkdir -p "$cache/unpacking"
printf 'payload\n' > "$cache/unpacking/AppRun"
mkdir -p "$cache/.pruning.leftover"
printf 'payload\n' > "$cache/.pruning.leftover/AppRun"

# An older extraction a running app still maps a file from.
cp "$(command -v sleep)" "$cache/busy-old/sleep"
"$cache/busy-old/sleep" 300 &
busy=$!
for _ in $(seq 100); do
  grep -qF "$cache/busy-old/" "/proc/$busy/maps" 2>/dev/null && break
  sleep 0.05
done
grep -qF "$cache/busy-old/" "/proc/$busy/maps" || fail "fixture process never mapped busy-old"

appimage-cache-prune | tee log
kill "$busy"

for gone in beeper-old legacy-old .pruning.leftover .pruning.beeper-old; do
  [ ! -e "$cache/$gone" ] || fail "$gone should have been removed"
done
for kept in beeper-new wispr-only legacy-new busy-old busy-new unpacking; do
  [ -e "$cache/$kept" ] || fail "$kept should have been kept"
done
grep -qF "keep $cache/busy-old: older busy.desktop, still in use" log \
  || fail "busy-old was not kept for being in use"

# A cache that does not exist yet is not an error.
XDG_CACHE_HOME=$PWD/empty appimage-cache-prune

touch "$out"
