echo "xprintidle" >> "$FAKE_LOG"
n=$(cat "$FAKE_LOG.idle" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$FAKE_LOG.idle"
set -- ${FAKE_IDLE_SEQ:-3600000}
[ "$n" -le "$#" ] || n=$#
eval "echo \$$n"
