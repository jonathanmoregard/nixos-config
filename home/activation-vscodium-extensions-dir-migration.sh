extDir="$HOME/.vscode-oss/extensions"
if [ -d "$extDir" ] && [ ! -L "$extDir" ]; then
  moved="$extDir.pre-nix-$(date -u +%Y%m%dT%H%M%SZ)"
  echo "vscodium: $extDir is an unmanaged directory and the declared" \
       "extension set belongs at that path; moving it to $moved" >&2
  run mv "$extDir" "$moved"
fi
