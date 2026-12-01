set -eu
PATH=/run/current-system/sw/bin:$PATH
KITTY=@kitty@/bin/kitty
XDOTOOL=@xdotool@/bin/xdotool
sock=unix:/tmp/kitty-selection.sock
res=/tmp/kitty-selection.txt
ready=/tmp/kitty-selection.ready
log=/tmp/kitty-selection.log

@waitForSh@
@focusKittySh@

rm -f "$res" "$ready"

# No --config: this must exercise the DEPLOYED chain, xclip pipeline and
# all. Press 1 therefore leaves a real xclip clipboard owner behind, which
# is exactly what the desktop does and is harmless here -- Phase A2 has
# finished with the clipboard and the session phases that follow do not
# touch it.
$KITTY -o allow_remote_control=yes --listen-on "$sock" \
  @python3@/bin/python3 @selectObserverPy@ "$res" "$ready" \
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
  echo "FAIL: the selection observer never started in the pane" >&2
  cat "$log" >&2 || true
  exit 1
fi

focus_one_kitty

$XDOTOOL mousemove --window "$wid" 20 20 mousedown 1 \
         mousemove --window "$wid" 60 30 \
         mousemove --window "$wid" 480 70 mouseup 1

# Instrument check, deliberately distinct from a verdict about the keymap.
if ! wait_for 50 "$KITTY @ --to $sock get-text --extent selection \
    | tr -d '[:space:]' | grep -q SELECTME"; then
  echo "FAIL: the drag selected nothing, so this run measured the drag" \
       "and not the binding -- the keymap verdict is UNKNOWN, not bad" >&2
  exit 1
fi
echo "selection confirmed in the pane"

$XDOTOOL key ctrl+c
# A consumed key produces no observable event, so there is nothing to poll
# for here; this waits long enough that a SIGINT would have landed. The
# press-2 assertion below is the one that polls.
wait_for 10 false || true
after1=$(cat "$res")
if [ "$after1" != "INTERRUPTS=0" ]; then
  echo "FAIL: ctrl+c WITH a selection interrupted ($after1); the copy" \
       "half of the chain is not consuming the key" >&2
  exit 1
fi

$XDOTOOL key ctrl+c
if ! wait_for 100 "grep -qx INTERRUPTS=1 $res"; then
  echo "FAIL: the second ctrl+c did not interrupt (observed" \
       "$(cat "$res" 2>/dev/null || echo '<none>')), so a stale selection" \
       "is swallowing interrupts -- clear_selection is not doing its job" >&2
  cat "$log" >&2 || true
  exit 1
fi
echo "PASS copy consumes ctrl+c, and the next ctrl+c interrupts again"
