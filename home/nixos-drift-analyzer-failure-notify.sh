message="NixOS drift analyzer failed — inspect: journalctl --user -u nixos-drift-analyzer.service"
printf '%s\n' "$message"
notify-send --urgency=critical "NixOS drift analyzer failed" "$message" || true
