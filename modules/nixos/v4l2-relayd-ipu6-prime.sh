# Pull one frame from /dev/video50 to force gst caps negotiation, retrying for
# ~15 s while the relay starts. Always exits 0 so it never fails the main unit.
for _ in $(seq 1 15); do
  if timeout 1 v4l2-ctl -d /dev/video50 \
      --stream-mmap --stream-count=1 \
      --stream-to=/dev/null >/dev/null 2>&1; then
    exit 0
  fi
  sleep 1
done
exit 0
