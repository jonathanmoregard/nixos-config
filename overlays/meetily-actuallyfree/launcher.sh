# meetily launcher: runs the app with an echo-cancelled mic while it is open.
#
# A call played on speakers reaches Meetily twice: as system audio and again
# through the mic, so every transcript line comes out duplicated. While the
# app runs, this keeps PipeWire's WebRTC echo canceller running as a separate
# client ("Echo-cancelled mic (Meetily)" = the mic minus what the speakers
# play), and MEETILY_PULSE_SOURCE makes it Meetily's default mic (a name only
# Meetily reads: libpulse's PULSE_SOURCE would reach every program the app
# starts, a browser opened from a link included). It stops with the app.
#
# The canceller follows the default mic, checked every 2 s, because the app
# runs all session (it starts at login): it runs only while the default is a
# wired mic (alsa_input.*), and moves when that changes. A Bluetooth headset
# gets none: holding its mic open would switch it to the low-quality call
# profile, and headphones have no speaker echo to cancel. With no canceller,
# MEETILY_PULSE_SOURCE names a missing source and the app takes the default
# mic instead, so recording never depends on the canceller. A canceller whose
# source is gone (PipeWire restarted under it: the process lives on,
# disconnected) or whose mic is gone (unplugged) is stopped and started again.
# A default-mic lookup that fails keeps the canceller as it is: only a lookup
# that names another mic moves it. The follower also ends, with its canceller,
# when the launcher is gone (killed without running its traps).
#
# The canceller keeps its mic open (about 5% of one core).
#   MEETILY_ECHO_CANCEL=0          off
#   MEETILY_ECHO_CANCEL_MICS=GLOB  which default mics get one (default alsa_input.*)
#   MEETILY_ECHO_CANCEL_SOURCE     the canceller's node name (the smoke test's own)
# MEETILY_UNWRAPPED is prepended by overlays/meetily-actuallyfree.nix.

source_name=${MEETILY_ECHO_CANCEL_SOURCE:-meetily-echo-cancel-source}
# The app finds its mic by description, so a test source gets its own.
source_desc=${MEETILY_ECHO_CANCEL_SOURCE:-Echo-cancelled mic (Meetily)}
mics=${MEETILY_ECHO_CANCEL_MICS:-alsa_input.*}

# The default mic's node name; fails when wpctl does (PipeWire busy or gone).
default_mic() {
  local info
  info=$(wpctl inspect @DEFAULT_AUDIO_SOURCE@ 2>/dev/null) || return 1
  sed -n 's/^[ *]*node\.name = "\(.*\)"$/\1/p' <<<"$info" | head -n 1
}

# Runs in the background for the app's lifetime; see the header.
follow_default_mic() {
  local aec_pid="" conf="" mic="" want nodes _ retry_at="" launcher=$$
  stop() {
    if [[ -n "$aec_pid" ]]; then kill "$aec_pid" 2>/dev/null || true; wait "$aec_pid" 2>/dev/null || true; fi
    if [[ -n "$conf" ]]; then rm -f "$conf"; fi
    aec_pid="" conf="" mic=""
  }
  trap 'stop; exit 0' TERM INT HUP
  trap stop EXIT
  while :; do
    kill -0 "$launcher" 2>/dev/null || { stop; exit 0; }
    if [[ -n "$aec_pid" ]]; then
      if ! kill -0 "$aec_pid" 2>/dev/null; then
        stop
      else
        # A listing that fails proves nothing: only one lacking a node stops it.
        if nodes=$(pw-cli ls Node 2>/dev/null); then
          [[ "$nodes" == *"\"$source_name\""* && "$nodes" == *"\"$mic\""* ]] || stop
        fi
      fi
    fi
    # A failed lookup keeps whatever runs now (checked just above).
    want=$(default_mic) || want=$mic
    # Our own source as the default: keep whatever runs now.
    [[ "$want" == "$source_name" ]] && want=$mic
    # shellcheck disable=SC2053 # $mics is a glob on purpose
    [[ "$want" == $mics ]] || want=""
    # A start that failed is tried again after a minute (a busy login, a
    # PipeWire restart), without a message each time.
    if [[ -n "$retry_at" && -z "$aec_pid" && "$want" == "$mic" ]] && ((SECONDS >= retry_at)); then mic=""; fi
    if [[ "$want" != "$mic" ]]; then
      local retrying=$retry_at
      retry_at=""
      stop
      if [[ -n "$want" ]]; then
        # A config that cannot be made or written is a failed start (below).
        if ! conf=$(mktemp --tmpdir meetily-echo-cancel.XXXXXX.conf) || ! cat >"$conf" <<CONF; then
context.properties = { log.level = 2 }
context.spa-libs = {
  audio.convert.* = audioconvert/libspa-audioconvert
  support.*       = support/libspa-support
}
context.modules = [
  { name = libpipewire-module-rt flags = [ ifexists nofail ] }
  { name = libpipewire-module-protocol-native }
  { name = libpipewire-module-client-node }
  { name = libpipewire-module-adapter }
  { name = libpipewire-module-echo-cancel
    args = {
      library.name = aec/libspa-aec-webrtc
      # Echo reference: whatever the default speakers play.
      monitor.mode = true
      capture.props = {
        node.name = "$source_name-capture"
        target.object = "$want"
        node.dont-reconnect = true
      }
      source.props = {
        node.name = "$source_name"
        node.description = "$source_desc"
      }
    }
  }
]
CONF
          rm -f "$conf"
          conf=""
        fi
        nodes=""
        if [[ -n "$conf" ]]; then
          pipewire -c "$conf" >/dev/null 2>&1 &
          aec_pid=$!
          for _ in $(seq 30); do
            nodes=$(pw-cli ls Node 2>/dev/null || true)
            [[ "$nodes" == *"\"$source_name\""* ]] && break
            kill -0 "$aec_pid" 2>/dev/null || break
            sleep 0.1
          done
        fi
        if [[ "$nodes" != *"\"$source_name\""* ]]; then
          if [[ -z "$retrying" ]]; then
            echo "meetily: echo cancellation did not start for $want; the app records the plain mic, retrying every minute" >&2
          fi
          # Retried in a minute, or at once when the default changes.
          retry_at=$((SECONDS + 60))
          stop
        fi
        mic=$want
      fi
    fi
    sleep 2 &
    wait $! || true
  done
}

follower=""
if [[ "${MEETILY_ECHO_CANCEL:-1}" != 0 ]]; then
  export MEETILY_PULSE_SOURCE="$source_name"
  follow_default_mic &
  follower=$!
fi
cleanup() {
  if [[ -n "$follower" ]]; then kill "$follower" 2>/dev/null || true; wait "$follower" 2>/dev/null || true; fi
}
trap cleanup EXIT

# Background + wait, so a TERM to the launcher reaches the app and the
# canceller still stops.
"$MEETILY_UNWRAPPED" "$@" &
app_pid=$!
signalled=""
trap 'signalled=1; kill -TERM "$app_pid" 2>/dev/null || true' TERM INT HUP
status=0
wait "$app_pid" || status=$?
# A trapped signal interrupts a wait; keep waiting while the app lives, so a
# second TERM cannot run the cleanup (and stop the canceller) mid-shutdown.
while kill -0 "$app_pid" 2>/dev/null; do wait "$app_pid" || status=$?; done
# Asked to stop (systemd at logout, a stop): an app ended by the TERM passed
# on to it stopped as asked, not failed.
if [[ -n "$signalled" && "$status" == 143 ]]; then status=0; fi
exit "$status"
