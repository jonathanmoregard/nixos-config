set -eu
PATH=/run/current-system/sw/bin:$PATH
# The raw binary, not the PATH wrapper (see vm-kitty-paste-decision.sh).
KITTY=@kitty@/bin/kitty
# xdotool is the instrument, not the thing under test, so pin it instead
# of resolving it from the session's PATH.
XDOTOOL=@xdotool@/bin/xdotool
sock=unix:/tmp/kitty-interrupt.sock
res=/tmp/kitty-interrupt.txt
ready=/tmp/kitty-interrupt.ready
log=/tmp/kitty-interrupt.log

@waitForSh@
@focusKittySh@

rm -f "$res" "$ready"

$KITTY -o allow_remote_control=yes --listen-on "$sock" \
  @python3@/bin/python3 @interruptObserverPy@ "$res" "$ready" \
  >"$log" 2>&1 &
kpid=$!
# `wait` as well as `kill`: this script returning before kitty is
# reaped would leave its window alive for the next phase to count.
trap 'kill $kpid 2>/dev/null || true; wait $kpid 2>/dev/null || true' EXIT

if ! wait_for 600 "$KITTY @ --to $sock ls"; then
  echo "FAIL: test kitty never opened its socket" >&2
  cat "$log" >&2 || true
  exit 1
fi
if ! wait_for 300 "grep -qx READY $ready"; then
  echo "FAIL: the SIGINT observer never started in the pane" >&2
  cat "$log" >&2 || true
  exit 1
fi

focus_one_kitty
$XDOTOOL key ctrl+c

if ! wait_for 100 "grep -qx INTERRUPTED $res"; then
  echo "FAIL: ctrl+c with nothing selected did not reach the program," \
       "so the interrupt is gone" >&2
  echo "  observed: $(cat "$res" 2>/dev/null || echo '<no result file>')" >&2
  cat "$log" >&2 || true
  exit 1
fi
echo "PASS ctrl+c with nothing selected still interrupts the program"
