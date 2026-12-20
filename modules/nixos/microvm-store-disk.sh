# Build a microVM's read-only /nix/store image as host state, before the VM
# starts. Same contents, flags and label check as microvm.nix's store-disk
# derivation; the image is just not a store path, so no closure carries it.
#
# usage: microvm-store-disk CLOSURE_FILE IMAGE [MKFS_EROFS_FLAG...]
#   CLOSURE_FILE  writeClosure output: one store path per line
#   IMAGE         image to (re)build; IMAGE.closure stamps what it was built from
set -euo pipefail

closure=$1
image=$2
shift 2

if ! grep -q '^/nix/store/' "$closure"; then
  echo "closure file $closure lists no store paths; refusing to build an empty store disk" >&2
  exit 1
fi

# Everything the image depends on, as upstream's derivation hash would cover
# it: the contents, the mkfs.erofs build and its flags.
key=$(printf '%s\n' "$closure" "$(command -v mkfs.erofs)" "$@")
stamp="$image.closure"
if [[ -f $image && -f $stamp && "$(cat "$stamp")" == "$key" ]]; then
  echo "store disk $image is current for $closure"
  exit 0
fi

dir=$(dirname "$image")
name=$(basename "$image")
# A build killed outright (SIGKILL, OOM, power loss) skips the EXIT trap.
# systemd runs one start of this image's unit at a time, so any build dir of
# this image is a leftover.
find "$dir" -maxdepth 1 -name ".build.$name.*" -exec rm -rf -- {} +
work=$(mktemp -d "$dir/.build.$name.XXXXXX")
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

# On disk before either rename, so a crash cannot leave a stamp naming an
# image whose blocks never landed.
chmod 0644 "$work/image"
sync "$work/image"
mv -f "$work/image" "$image"
printf '%s\n' "$key" > "$stamp.tmp"
sync "$stamp.tmp"
mv -f "$stamp.tmp" "$stamp"
sync "$dir"
