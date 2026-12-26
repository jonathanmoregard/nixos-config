echo "nix-memory-run $*" >> "$FAKE_LOG"
n=$(cat "$FAKE_LOG.lock" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$FAKE_LOG.lock"
i=0; code=0
for word in ${FAKE_LOCK_SEQ:-0}; do i=$((i + 1)); code=$word; [ "$i" -ge "$n" ] && break; done
[ "$code" = 0 ] || exit "$code"
[ "$1" = "--nonblock" ] && shift
[ "$1" = "--" ] && shift
exec "$@"
