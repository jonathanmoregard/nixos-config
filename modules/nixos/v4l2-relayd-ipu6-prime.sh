# Force gst caps negotiation by pulling one frame from
# /dev/video50. Retry up to ~15s in case the relay is still
# starting; exit 0 unconditionally so we never poison the
# main unit (prefix `-` in ExecStartPost already ignores
# exit codes, this is belt-and-braces).
for _ in $(seq 1 15); do
  if timeout 1 v4l2-ctl -d /dev/video50 \
      --stream-mmap --stream-count=1 \
      --stream-to=/dev/null >/dev/null 2>&1; then
    exit 0
  fi
  sleep 1
done
exit 0
