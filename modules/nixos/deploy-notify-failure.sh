set -e
SHA=$(@coreutils@/bin/tail -1 /var/lib/nixos-deploy/poison-latch 2>/dev/null || echo unknown)
@libnotify@/bin/notify-send -u critical "nixos-deploy FAILED" \
  "Commit $SHA failed activation. Recovery: sudo nixos-rebuild switch --rollback"
