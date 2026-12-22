set -eu
PATH=/run/current-system/sw/bin:$PATH
PNG=/tmp/paste-decision.png
TOKEN=PASTEDECISIONTOKEN
# The raw binary, never a bare `kitty`: on the deployed PATH that is the
# session-restoring wrapper from home/kitty.nix, which ends in
# `exec kitty -1`, and under single-instance a second invocation hands off
# to the running instance, so --listen-on would never open a socket.
KITTY=@kitty@/bin/kitty

@waitForSh@

# Only ever the clipboard owner this script started. `pkill -f 'xclip
# -selection clipboard'` would also reap an owner belonging to the user's
# own session -- harmless in a disposable VM, wrong as a habit, and the
# pid costs nothing to keep.
owner=""
stop_owner() {
  [ -n "$owner" ] || return 0
  kill "$owner" 2>/dev/null || true
  wait_for 50 "! kill -0 $owner 2>/dev/null" || true
  owner=""
}
trap stop_owner EXIT

decider=$(command -v kitty-paste-smart || true)
if [ -z "$decider" ]; then
  echo "FAIL: kitty-paste-smart is not on the deployed PATH" >&2
  exit 1
fi
echo "decider: $decider"

# A real 1x1 PNG, so an image clipboard is an image and not a guess.
printf '%s' \
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg==' \
  | base64 -d > "$PNG"

# One kitty per case, each on its own socket with a fresh observer, so a
# case cannot read bytes left over from the previous one and none of them
# disturb the session phases that follow.
probe_case() {
  # $1 = case name, $2 = clipboard setup command, $3 = condition that
  # proves the clipboard is really serving what this case needs before a
  # decision is asked for. Per-case rather than one shared predicate: the
  # text case checks the served CONTENT, so it cannot pass by agreeing
  # with the same TARGETS reasoning the decider under test uses.
  name=$1
  setup=$2
  ready=$3
  sock=unix:/tmp/paste-decision-$name.sock
  res=/tmp/paste-decision-$name.txt
  rdy=/tmp/paste-decision-$name.ready
  log=/tmp/paste-decision-$name.log

  # So a re-run in the same VM cannot read a previous case's result.
  rm -f "$res" "$rdy"

  stop_owner
  # The redirect: xclip as clipboard owner never exits, so it would hold an
  # inherited pipe open forever; the result travels by file instead.
  # The `&` inside the eval'd string: `eval "$setup" &` would background the
  # eval builtin, making $! a subshell whose child is xclip, and killing it
  # would leave the real owner alive to fight the next case. With the `&`
  # inside, $! is xclip itself.
  eval "$setup >/dev/null 2>&1 &"
  owner=$!
  if ! wait_for 100 "$ready"; then
    echo "FAIL: $name: clipboard never served the case's own payload" >&2
    return 1
  fi

  $KITTY -o allow_remote_control=yes --listen-on "$sock" \
    @python3@/bin/python3 @pasteObserverPy@ "$res" "$rdy" \
    >"$log" 2>&1 &
  kpid=$!
  if ! wait_for 600 "$KITTY @ --to $sock ls"; then
    echo "FAIL: $name: test kitty never opened its socket" >&2
    cat "$log" >&2 || true
    kill $kpid 2>/dev/null || true
    return 1
  fi
  # The socket says kitty is up, not that the observer has left canonical
  # mode and had its keyboard-protocol push processed; asking for a decision
  # before that loses an image case's keypress to VLNEXT.
  if ! wait_for 300 "grep -qx READY $rdy"; then
    echo "FAIL: $name: the observer never confirmed the kitty keyboard" \
         "protocol, so a keypress could not have been observed reliably" >&2
    cat "$log" >&2 || true
    kill $kpid 2>/dev/null || true
    return 1
  fi

  # >/dev/null: `launch` prints the new window id, and a background launch
  # has none, so it otherwise prints a bare 0 into the lane's output.
  $KITTY @ --to "$sock" launch --type=background \
    --allow-remote-control "$decider" >/dev/null

  # The observer writes NOTHING first and repr(buf) on the first byte, so "no
  # longer NOTHING" means something arrived. A timeout is not failed on: the
  # per-case assertion below says whether nothing or the wrong thing arrived.
  # The `-f` test matters: grep exits 2 on a missing file and `!` makes that
  # success, so the wait would end at once.
  wait_for 100 "[ -f $res ] && ! grep -qx NOTHING $res" || true

  kill $kpid 2>/dev/null || true
  wait $kpid 2>/dev/null || true
}

rc=0

echo "--- image case"
probe_case image \
  "xclip -selection clipboard -t image/png -i $PNG" \
  "xclip -selection clipboard -t TARGETS -o | grep -qx image/png" || rc=1
got=$(cat /tmp/paste-decision-image.txt 2>/dev/null || true)
echo "    observed: $got"
case $got in
  *'118;5u'*)
    echo "PASS image clipboard -> real keypress handed to the application" ;;
  *"$TOKEN"*)
    echo "FAIL: image clipboard pasted text instead of handing over the key" >&2
    rc=1 ;;
  *)
    echo "FAIL: image clipboard delivered neither the key nor a paste" >&2
    rc=1 ;;
esac

echo "--- text case"
probe_case text \
  "printf '%s' $TOKEN | xclip -selection clipboard -i" \
  "xclip -selection clipboard -o | grep -qx $TOKEN" || rc=1
got=$(cat /tmp/paste-decision-text.txt 2>/dev/null || true)
echo "    observed: $got"
case $got in
  *"$TOKEN"*)
    echo "PASS text clipboard -> pasted the text" ;;
  *'118;5u'*)
    echo "FAIL: text clipboard handed over the key instead of pasting" >&2
    rc=1 ;;
  *)
    echo "FAIL: text clipboard delivered neither a paste nor the key" >&2
    rc=1 ;;
esac

exit $rc
