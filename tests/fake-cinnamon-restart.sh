#!@bash@/bin/bash
echo restarted >> "$CINNAMON_RESCUE_RESTART_LOG"
if [ "${FAKE_RESTART_TAKES_OVER:-0}" = 1 ]; then
  : > "$FAKE_TAKEOVER_MARKER"
fi
