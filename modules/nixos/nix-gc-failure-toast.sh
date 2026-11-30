[ -e @record@ ] || exit 0
@libnotify@/bin/notify-send -u critical "nix-gc FAILED" \
  "Scheduled Nix GC failed; no scheduled GC runs until fixed. Inspect: journalctl -u nix-gc.service -n 100" \
  || echo "notify-send failed (no session bus?); @record@ still reaches Claude"
