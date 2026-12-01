set -u

STATE_DIR=/run/ipu6-camera-watchdog
LAST_RESTART_FILE="$STATE_DIR/last-restart-epoch"
WEDGE_SEEN_FILE="$STATE_DIR/last-wedge-epoch"
BURST_FILE="$STATE_DIR/restart-burst-count"
GAVEUP_FILE="$STATE_DIR/gave-up"
NOTIFY_FILE=/run/ipu6-camera-notify/wedged
RELAY=v4l2-relayd-ipu6.service
WEDGE_RE='waitFrame, time out happens'
THRASH_RE='Scheduled restart job'
# The HAL emits waitFrame every ~5s early in a wedge, backing off to
# ~60s after the first minute (measured). 2 lines in a 150s window
# catches both cadences while a benign single timeout at stream
# start stays below threshold.
WEDGE_THRESHOLD=2
# Relay auto-restarts run at RestartSec=5s when icamerasrc dies at
# pipeline build; 5 scheduled restarts in the window means a crash
# loop, not a one-off blip (boot settling produces a handful at
# most, and OnBootSec delays the first tick past it).
THRASH_THRESHOLD=5
LOOKBACK_S=150
# Never count journal lines received before (last restart +
# margin): the dying relay's buffered stdout flushes at kill time,
# landing right at the restart timestamp, and must not be mistaken
# for a fresh wedge.
ANCHOR_MARGIN_S=5
# 2 = "a restart didn't fix it, and neither did the next" — past
# that the wedge is in kernel/firmware and only a reboot escapes.
GIVEUP_AFTER=2
RENOTIFY_S=3600
# A real recovery takes one restart (~5-20s incl. the relay's own
# prime). Rapid icamerasrc start/stop is itself a documented wedge
# trigger, so give each rebuild room to settle. State in /run
# (tmpfs) is wiped on reboot — correct, a reboot clears any wedge.
COOLDOWN_S=60
# Quiet streak required before burst/give-up state clears. MUST
# exceed the worst CamHAL stdout flush interval (~4 min measured):
# clearing on a single quiet tick would reset the burst counter
# between delayed log bursts and the give-up latch could never
# fire on a hard wedge.
CLEAR_AFTER_S=600

mkdir -p "$STATE_DIR"

# Read a non-negative integer from a state file. Strips non-digits
# and clamps to 12 chars. Empty/missing/corrupt -> 0. Without this,
# arithmetic on a garbage byte would abort the script under -e/-u
# and brick the watchdog forever (see healthcheck rationale).
read_int() {
  local v
  v=$(cat "$1" 2>/dev/null | tr -cd '0-9' | head -c 12)
  [ -z "$v" ] && v=0
  printf '%s' "$v"
}

now=$(date +%s)

window_start=$((now - LOOKBACK_S))
anchor=$(( $(read_int "$LAST_RESTART_FILE") + ANCHOR_MARGIN_S ))
if [ "$anchor" -gt "$window_start" ]; then
  window_start=$anchor
fi
since_ts=$(date -d "@$window_start" "+%Y-%m-%d %H:%M:%S" 2>/dev/null) || since_ts="$LOOKBACK_S sec ago"

journal=$(journalctl -u "$RELAY" --since "$since_ts" --no-pager 2>/dev/null) || journal=""
# grep -c exits 1 on zero matches; `|| true` keeps that from
# aborting the assignment under -e.
wedge_lines=$(printf '%s' "$journal" | grep -c "$WEDGE_RE") || true
thrash_lines=$(printf '%s' "$journal" | grep -c "$THRASH_RE") || true
wedge_lines=$(printf '%s' "$wedge_lines" | tr -cd '0-9'); [ -n "$wedge_lines" ] || wedge_lines=0
thrash_lines=$(printf '%s' "$thrash_lines" | tr -cd '0-9'); [ -n "$thrash_lines" ] || thrash_lines=0

wedged=0
if [ "$wedge_lines" -ge "$WEDGE_THRESHOLD" ] || [ "$thrash_lines" -ge "$THRASH_THRESHOLD" ]; then
  wedged=1
fi

if [ "$wedged" -eq 0 ]; then
  # Quiet tick. Clear latches only after a sustained quiet streak —
  # absence of lines is NOT proof of health while CamHAL stdout may
  # still be buffering (see CLEAR_AFTER_S rationale).
  if [ -e "$GAVEUP_FILE" ] || [ "$(read_int "$BURST_FILE")" -gt 0 ]; then
    last_wedge=$(read_int "$WEDGE_SEEN_FILE")
    if [ $((now - last_wedge)) -ge "$CLEAR_AFTER_S" ]; then
      echo "watchdog: quiet for ${CLEAR_AFTER_S}s+; clearing restart-burst/give-up state"
      rm -f "$GAVEUP_FILE"
      echo 0 > "$BURST_FILE"
    fi
  fi
  exit 0
fi

echo "watchdog: wedge signal (waitFrame=$wedge_lines, relay-restarts=$thrash_lines in window)"
echo "$now" > "$WEDGE_SEEN_FILE"

# Give-up gate: stop restarting once the burst budget is spent.
burst=$(read_int "$BURST_FILE")
if [ "$burst" -ge "$GIVEUP_AFTER" ]; then
  mkdir -p "${NOTIFY_FILE%/*}" 2>/dev/null || true
  if [ ! -e "$GAVEUP_FILE" ]; then
    : > "$GAVEUP_FILE"
    echo "$now" > "$NOTIFY_FILE" || true
    echo "watchdog: GIVING UP after $burst restarts without recovery; reboot needed. Inspect: journalctl -u $RELAY"
  else
    last_notify=$(read_int "$NOTIFY_FILE")
    if [ $((now - last_notify)) -ge "$RENOTIFY_S" ]; then
      echo "$now" > "$NOTIFY_FILE" || true
    fi
    echo "watchdog: given up ($burst restarts without recovery); awaiting reboot"
  fi
  exit 0
fi

# Cooldown gate.
last=$(read_int "$LAST_RESTART_FILE")
since_last=$((now - last))
if [ "$since_last" -lt "$COOLDOWN_S" ]; then
  echo "watchdog: wedge but cooldown active (${since_last}s < ${COOLDOWN_S}s); not restarting"
  exit 0
fi

# Recover: restart the relay. The new relayd reads the loopback's
# client-usage count on subscribe and rebuilds the icamerasrc
# producer against the still-attached consumer; its ExecStartPost
# prime covers the no-consumer case. No frame-grab here — a second
# reader's REQBUFS gets EBUSY (or worse) while a consumer streams.
# --no-block keeps this oneshot short; the next ticks verify.
echo "$now" > "$LAST_RESTART_FILE"
echo $((burst + 1)) > "$BURST_FILE"
echo "watchdog: recovering — restarting $RELAY (rebuilds the icamerasrc producer)"
systemctl restart --no-block "$RELAY" || true
exit 0
