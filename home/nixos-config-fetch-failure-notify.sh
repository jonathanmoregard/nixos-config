message="NixOS config fetch failed — inspect: journalctl --user -u nixos-config-fetch.service"
printf '%s\n' "$message"
# Offline → no toast; see home/network-online-script.nix.
if ! network-online; then
  echo "network offline — desktop notification suppressed"
  exit 0
fi
notify-send --urgency=critical "NixOS config fetch failed" "$message" || true
