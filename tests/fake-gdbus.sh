#!@bash@/bin/bash
mode="${FAKE_GDBUS_MODE:-alive}"
args="$*"
# A started replacement owns the name, so "unowned" has to be able to
# become owned -- otherwise a started window manager could never be
# observed to take over and that assertion could not pass honestly.
took_over() {
  [ -n "${FAKE_TAKEOVER_MARKER:-}" ] && [ -e "$FAKE_TAKEOVER_MARKER" ]
}
case "$args" in
  *"org.freedesktop.DBus.GetNameOwner org.Cinnamon"*)
    if [ "$mode" = unowned ] && ! took_over; then
      echo "Error: org.Cinnamon has no owner" >&2
      exit 1
    fi
    echo "(':1.42',)" ;;
  *"org.freedesktop.DBus.GetConnectionUnixProcessID org.Cinnamon"*)
    if [ "$mode" = unowned ] && ! took_over; then
      echo "Error: org.Cinnamon has no owner" >&2
      exit 1
    fi
    # PID 1 always exists, so the /proc capture has a real target.
    echo "(uint32 ${FAKE_PID:-1},)" ;;
  *"org.freedesktop.DBus.Properties.Get org.Cinnamon CinnamonVersion"*)
    case "$args" in
      *"--dest org.Cinnamon "*) : ;;
      *) echo "FAKE: property read not aimed at org.Cinnamon: $args" >&2; exit 64 ;;
    esac
    case "$args" in
      *"--object-path /org/Cinnamon "*) : ;;
      *) echo "FAKE: property read on wrong object path: $args" >&2; exit 64 ;;
    esac
    # A replacement that has taken over makes the property read answer
    # again, which is how a verified recovery is distinguished from a
    # launch that blocked in XWindowEvent and never managed anything.
    if [ "$mode" = alive ] || took_over; then
      echo "(<'6.6.9'>,)"
    else
      echo "Error: Timeout was reached" >&2
      exit 1
    fi ;;
  *Peer.Ping*|*Introspect*)
    echo "FAKE: probed with a call GDBus answers off the main loop: $args" >&2
    exit 64 ;;
  *)
    echo "FAKE: unexpected call: $args" >&2
    exit 64 ;;
esac
