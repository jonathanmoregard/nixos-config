for sock in /tmp/kitty.sock-*; do
  [ -S "$sock" ] || continue
  @kitty@/bin/kitty @ --to "unix:$sock" load-config \
    2>/dev/null || true
done
