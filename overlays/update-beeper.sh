set -euo pipefail
file="${BEEPER_NIX_FILE:-overlays/beeper.nix}"
if [[ ! -f "$file" ]]; then
  echo "update-beeper: $file not found (run from repo root)" >&2
  exit 1
fi

redirect="$(curl --silent --output /dev/null --write-out '%{redirect_url}' \
  https://api.beeper.com/desktop/download/linux/x64/stable/com.automattic.beeper.desktop)"
new_version="$(echo "$redirect" | grep --only-matching --extended-regexp '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
if [[ -z "$new_version" ]]; then
  echo "update-beeper: could not parse version from redirect '$redirect'" >&2
  exit 1
fi

cur_version="$(grep --only-matching --perl-regexp '(?<=version = ")[0-9.]+' "$file" | head -1)"
if [[ "$new_version" = "$cur_version" ]]; then
  echo "update-beeper: already at $cur_version"
  exit 0
fi

new_url="https://beeper-desktop.download.beeper.com/builds/Beeper-${new_version}-x86_64.AppImage"
raw="$(nix-prefetch-url --type sha256 "$new_url")"
sri="$(nix hash convert --hash-algo sha256 --to sri "$raw")"

sed -i "s|version = \"$cur_version\"|version = \"$new_version\"|" "$file"
sed -i -E "s|hash = \"sha256-[A-Za-z0-9+/=]+\"|hash = \"$sri\"|" "$file"

echo "update-beeper: bumped $cur_version -> $new_version ($sri)"
