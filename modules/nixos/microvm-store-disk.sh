# Build a microVM's read-only /nix/store image as host state, before the VM
# starts. Same contents, flags and label check as microvm.nix's store-disk
# derivation; the image is just not a store path, so no closure carries it.
#
# usage: microvm-store-disk CLOSURE_FILE IMAGE [MKFS_EROFS_FLAG...]
#   CLOSURE_FILE  writeClosure output: one store path per line
#   IMAGE         image to (re)build; IMAGE.closure stamps what it holds
set -euo pipefail

closure=$1
image=$2
shift 2

if ! grep -q '^/nix/store/' "$closure"; then
  echo "closure file $closure lists no store paths; refusing to build an empty store disk" >&2
  exit 1
fi

stamp="$image.closure"
if [[ -f $image && -f $stamp && "$(cat "$stamp")" == "$closure" ]]; then
  echo "store disk $image is current for $closure"
  exit 0
fi

dir=$(dirname "$image")
work=$(mktemp -d "$dir/.build.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/store"

bwrap_args=(--dev-bind / / --chdir "$work")
while read -r path; do
  bwrap_args+=(--ro-bind "$path" "$work/store/$(basename "$path")")
done < <(sort -u "$closure")

echo "building store disk $image from $closure"
bwrap "${bwrap_args[@]}" -- \
  mkfs.erofs --quiet "$@" -T 0 --all-root -L nix-store --mount-point=/nix/store "$work/image" store

# The guest mounts /dev/disk/by-label/nix-store; an unlabelled image would
# drop it into an emergency shell with no TTY attached.
probe=$(blkid -p -o udev "$work/image")
if ! grep -qx 'ID_FS_TYPE=erofs' <<<"$probe" || ! grep -qx 'ID_FS_LABEL=nix-store' <<<"$probe"; then
  echo "store disk is not erofs labelled nix-store; blkid reported:" >&2
  printf '%s\n' "${probe:-<no output>}" >&2
  exit 1
fi

chmod 0644 "$work/image"
mv -f "$work/image" "$image"
printf '%s\n' "$closure" > "$stamp.tmp"
mv -f "$stamp.tmp" "$stamp"
