state="$FAKE_STATE"; scope=system
[ "$1" = --user ] && { scope=user; shift; }
verb=$1; shift; [ "$1" = -- ] && shift; unit=$1
[ "$verb" = show ] && unit=${*: -1}
echo "$scope $verb $unit" >> "$state/calls"
marker_of() {
  case "$1" in
    offline-ai-llm.service|memory-reserve-offline-ai.service) echo "$state/marker" ;;
    offline-ai-llm-coder.service|memory-reserve-offline-ai-coder.service) echo "$state/marker-coder" ;;
  esac
}
is_model() { case "$1" in offline-ai-llm.service|offline-ai-llm-coder.service) return 0 ;; *) return 1 ;; esac; }
any_marker() { [ -e "$state/marker" ] || [ -e "$state/marker-coder" ]; }
case "$verb" in
  is-active) if [ -e "$state/$scope/$unit" ]; then echo active; else echo inactive; exit 3; fi ;;
  show)
    case " $* " in
      *" LoadState "*) [ -e "$state/gone/$unit" ] && echo not-found || echo loaded ;;
      # A gated unit started while a marker stands was refused by its condition.
      *" ConditionResult "*) any_marker && [ -e "$state/gated/$unit" ] && echo no || echo yes ;;
      *) [ -e "$state/transient/$unit" ] && echo yes || echo no ;;
    esac
    exit 0 ;;
  stop)
    # A model unit that was running stops answering.
    if is_model "$unit" && [ -e "$state/$scope/$unit" ]; then rm -f "$state/healthy"; fi
    rm -f "$state/$scope/$unit"
    # The model unit's ExecStopPost stops its reservation, which removes
    # its marker; FAKE_STICKY_MARKER=1 is that stop failing, =2 the
    # reservation refusing to stop at all.
    marker=$(marker_of "$unit")
    if is_model "$unit" && [ "${FAKE_STICKY_MARKER:-0}" = 0 ]; then rm -f "$marker"; fi
    case "$unit" in memory-reserve-*) [ "${FAKE_STICKY_MARKER:-0}" != 2 ] && rm -f "$marker" ;; esac
    # Stopping a unit that holds GPU memory gives that memory back.
    if [ -e "$state/gpu/$unit" ]; then
      avail=$(sed -n 's/^MemAvailable: *\([0-9]*\) kB/\1/p' "$FAKE_MEMINFO")
      sed -i "s/^MemAvailable:.*/MemAvailable:   $((avail + $(cat "$state/gpu/$unit"))) kB/" "$FAKE_MEMINFO"
    fi
    exit 0 ;;
  start)
    case " $FAKE_REFUSE " in *" $unit "*) echo "refused $unit" >&2; exit 1 ;; esac
    # ConditionPathExists=!marker (one line per model): start returns 0 and does nothing.
    if any_marker && [ -e "$state/gated/$unit" ]; then exit 0; fi
    touch "$state/$scope/$unit"
    if is_model "$unit"; then
      # ExecStartPre starts the reservation (the marker), unless it fails;
      # the server becomes healthy, unless it never does.
      [ "${FAKE_NO_MARKER:-0}" = 1 ] || touch "$(marker_of "$unit")"
      [ "${FAKE_NEVER_HEALTHY:-0}" = 1 ] || touch "$state/healthy"
    fi
    exit 0 ;;
  freeze|thaw)
    # A frozen unit's memory goes to swap: it adds to MemAvailable in the
    # fake meminfo, and thawing takes it back.
    dir=$(find "$FAKE_CGROUP" -type d -name "$unit" | head -1)
    [ -n "$dir" ] || { echo "no such unit $unit" >&2; exit 1; }
    anon=$(cat "$dir/memory.current")
    avail=$(sed -n 's/^MemAvailable: *\([0-9]*\) kB/\1/p' "$FAKE_MEMINFO")
    if [ "$verb" = freeze ]; then echo 1 > "$dir/cgroup.freeze"; avail=$((avail + anon / 1024))
    else echo 0 > "$dir/cgroup.freeze"; avail=$((avail - anon / 1024)); fi
    sed -i "s/^MemAvailable:.*/MemAvailable:   $avail kB/" "$FAKE_MEMINFO"; exit 0 ;;
  *) exit 0 ;;
esac
