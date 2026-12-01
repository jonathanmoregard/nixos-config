echo "vulnix $*" >> "$FAKE_LOG"
vm=$(basename "$(dirname "${*: -1}")")
f="$FAKE_DIR/vulnix-$vm.json"
for _ in $(seq "$(cat "$FAKE_DIR/skipped" 2>/dev/null || echo 0)"); do
  echo "DEBUG:vulnix.nix:Skipping closure path without deriver: x" >&2
done
[ -f "$f" ] && cat "$f" || cat "$FAKE_DIR/vulnix.json"
exit "$(cat "$FAKE_DIR/vulnix.rc" 2>/dev/null || echo 2)"
