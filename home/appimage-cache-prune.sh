# appimage-cache-prune — remove the appimage-run extractions that a newer
# version of the same app has replaced.
#
# appimage-run unpacks every AppImage it runs into
# $XDG_CACHE_HOME/appimage-run/<sha256 of the file> and never removes one.
# Wispr Flow replaces its AppImage on every self-update, so each update
# strands a full extraction (~0.5 GB). (Beeper's launcher, home/beeper.nix,
# runs its image without appimage-run, so it leaves nothing here.)
#
# Extractions of one app share the name of the .desktop entry at their root.
# unsquashfs keeps file times from the image, so that entry's mtime is the
# build time and orders an app's versions. For each app the newest
# extraction is kept. An older one is removed unless a live process still
# maps a file from it. An extraction with no root .desktop entry yet (one
# still being unpacked) is never touched.

cache="${XDG_CACHE_HOME:-$HOME/.cache}/appimage-run"
[ -d "$cache" ] || exit 0

# Left by a run that was stopped between detaching an extraction and deleting it.
for stale in "$cache"/.pruning.*; do
  [ -e "$stale" ] || continue
  echo "remove $stale: left by an interrupted run"
  rm -rf -- "$stale"
done

in_use() {
  grep -qsF -- "$1/" /proc/[0-9]*/maps
}

declare -A entry_of newest_of newest_time
for dir in "$cache"/*/; do
  dir=${dir%/}
  [ -L "$dir" ] && continue
  root=$dir
  [ -d "$dir/squashfs-root" ] && root=$dir/squashfs-root
  mapfile -t entries < <(find "$root" -maxdepth 1 -type f -name '*.desktop' -printf '%f\n' | LC_ALL=C sort)
  if [ "${#entries[@]}" -eq 0 ]; then
    echo "keep $dir: no desktop entry at its root yet"
    continue
  fi
  entry=${entries[0]}
  time=$(stat -c %Y -- "$root/$entry")
  entry_of[$dir]=$entry
  if [ -z "${newest_of[$entry]:-}" ] || [ "$time" -gt "${newest_time[$entry]}" ]; then
    newest_of[$entry]=$dir
    newest_time[$entry]=$time
  fi
done

for dir in "${!entry_of[@]}"; do
  entry=${entry_of[$dir]}
  if [ "${newest_of[$entry]}" = "$dir" ]; then
    echo "keep $dir: newest $entry"
    continue
  fi
  if in_use "$dir"; then
    echo "keep $dir: older $entry, still in use"
    continue
  fi
  echo "remove $dir: older $entry than ${newest_of[$entry]}"
  # Detached first, so a launch during the delete unpacks afresh instead of
  # starting from a half-deleted tree.
  detached="$cache/.pruning.${dir##*/}"
  mv -T -- "$dir" "$detached"
  rm -rf -- "$detached"
done
