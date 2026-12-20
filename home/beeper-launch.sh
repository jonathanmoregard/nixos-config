# beeper — start Beeper's self-updating AppImage, from the menu and at login.
#
# Beeper ships its AppImage without the type-2 magic bytes ('AI' 0x02 at
# offset 8), so neither the binfmt handler nor appimage-run
# (modules/nixos/laptop.nix) takes it. The image's own runtime still mounts
# it; what the app then lacks is the libraries an FHS system has, and nix-ld
# loads those from NIX_LD_LIBRARY_PATH. Exported here, the extra libraries
# reach Beeper's process tree only, which includes the restart Beeper does
# itself after a self-update.

img="$HOME/.local/share/beeper/Beeper.AppImage"
icon="$HOME/.local/share/beeper/icon.png"
icon_in_image=usr/share/icons/hicolor/512x512/apps/beepertexts.png

# Electron sets no window icon, so the panel takes Beeper's from the menu
# entry (home/beeper.nix), which points at this copy of the image's own
# icon. The copy takes the image's mtime, so it is refreshed only once a
# self-update has replaced the image. A failure keeps the old icon and never
# stops the start.
refresh_icon() {
  local tmp
  tmp=$(mktemp -d "${icon%/*}/.icon.XXXXXX") || return 0
  if ! { (cd "$tmp" && "$img" --appimage-extract "$icon_in_image" >/dev/null 2>&1) &&
    touch -r "$img" -- "$tmp/squashfs-root/$icon_in_image" &&
    mv -f -- "$tmp/squashfs-root/$icon_in_image" "$icon"; }; then
    echo "beeper: could not take the icon from $img" >&2
  fi
  rm -rf -- "$tmp"
}

if [ "$img" -nt "$icon" ]; then
  refresh_icon
fi

export NIX_LD_LIBRARY_PATH="@libs@${NIX_LD_LIBRARY_PATH:+:$NIX_LD_LIBRARY_PATH}"
exec "$img" "$@"
