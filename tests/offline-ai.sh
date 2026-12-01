echo "offline-ai $*" >> "$FAKE_LOG"
case "$1" in
  down) sleep "${FAKE_DOWN_SLEEP:-0}"; exit 0 ;;
esac
sleep "${FAKE_SLEEP:-0}"
[ -z "${FAKE_STDERR:-}" ] || echo "$FAKE_STDERR" >&2
printf '%s\n' "${FAKE_ANSWER:-PONG}"
exit "${FAKE_EXIT:-0}"
