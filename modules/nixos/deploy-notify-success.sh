set -e
SHA=$(@coreutils@/bin/head -1 /var/lib/nixos-deploy/last-good 2>/dev/null || echo unknown)
@libnotify@/bin/notify-send -u low "nixos-deploy" "Applied $SHA"
