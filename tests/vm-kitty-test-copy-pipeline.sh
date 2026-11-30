set -euo pipefail
PAYLOAD='sudo sh -c '"'"'echo 0000:00:05.0 > /sys/bus/pci/drivers/intel-ipu6/unbind && sleep 1 && echo
  0000:00:05.0 > /sys/bus/pci/drivers/intel-ipu6/bind && sleep 2 && systemctl reset-failed
  v4l2-relayd-ipu6.service && systemctl restart v4l2-relayd-ipu6.service && sleep 4 &&
  systemctl is-active v4l2-relayd-ipu6.service && journalctl -u v4l2-relayd-ipu6.service
  --since "10 sec ago" --no-pager | tail -10'"'"
EXPECTED='sudo sh -c '"'"'echo 0000:00:05.0 > /sys/bus/pci/drivers/intel-ipu6/unbind && sleep 1 && echo 0000:00:05.0 > /sys/bus/pci/drivers/intel-ipu6/bind && sleep 2 && systemctl reset-failed v4l2-relayd-ipu6.service && systemctl restart v4l2-relayd-ipu6.service && sleep 4 && systemctl is-active v4l2-relayd-ipu6.service && journalctl -u v4l2-relayd-ipu6.service --since "10 sec ago" --no-pager | tail -10'"'"
rm -f /tmp/vm-kitty-copy-out
sh -c 'printf %s "$0" | kitty-copy-unwrap > /tmp/vm-kitty-copy-out' "$PAYLOAD"
RESULT=$(cat /tmp/vm-kitty-copy-out)
if [ "$RESULT" != "$EXPECTED" ]; then
  printf 'Phase A FAIL: unwrap pipeline did not recover the original single line\n' >&2
  printf 'payload:  %q\n' "$PAYLOAD" >&2
  printf 'expected: %q\n' "$EXPECTED" >&2
  printf 'got:      %q\n' "$RESULT" >&2
  exit 1
fi
# Result must be exactly one line — no embedded newlines.
LINES=$(printf '%s\n' "$RESULT" | awk 'END { print NR }')
if [ "$LINES" -ne 1 ]; then
  printf 'Phase A FAIL: unwrap produced %s lines, expected 1\n' "$LINES" >&2
  exit 2
fi
# Trailing-newline regression check. The kitten only writes what
# split/join produced; result must not end with \n. Auto-execute-
# on-paste safety.
if [ "$(tail -c1 /tmp/vm-kitty-copy-out | wc -c)" -ne 1 ] || \
   [ "$(tail -c1 /tmp/vm-kitty-copy-out)" = "" ]; then
  printf 'Phase A FAIL: output has trailing newline (would auto-execute on paste)\n' >&2
  exit 3
fi
echo "Phase A OK: TUI-wrapped 5-row payload unwrapped to original single line"
