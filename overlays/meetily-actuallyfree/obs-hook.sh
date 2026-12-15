# meetily-obs-hook: OBS records video while Meetily records audio. A Meetily
# lifecycle hook (the fork's docs/HOOKS.md), declared in home/meetily.nix:
#
#   recording_started -> meetily-obs-hook start
#   recording_stopped -> meetily-obs-hook stop
#
# The video goes to "$MEETILY_MEETING_DIR/video/", a folder of its own, so
# OBS's file names can never meet Meetily's (audio.mp4, mic.mp4, ...).
#
# start: with no OBS running, turns OBS's WebSocket server on in OBS's config
#   if it is off (auth on, a generated password; a config with the server
#   already on is used as it is, except that the hook never launches an OBS
#   whose server runs without a password; one that is not a JSON object is
#   left alone and fails the hook), then launches OBS minimised to the tray in its own
#   systemd user scope, so Meetily quitting never takes OBS down
#   mid-recording. Waits up to 30 s for the WebSocket, points OBS's recording
#   at the meeting's video folder and starts it. A meeting folder that is
#   gone by then (Meetily discarded the meeting) gets no recording. An OBS
#   already recording into another meeting's video folder (a sibling
#   meeting folder's video/: its Meetily died before the stop hook ran) is
#   stopped first; an OBS recording anywhere else (the user's own
#   recording) is left alone. An OBS whose recording ignores that folder
#   (Recording Type: Custom Output (FFmpeg)) fails the hook.
#   OBS saves the folder in the user's profile and it stays set after the
#   meeting: OBS's own recordings go to the last meeting's video/ folder
#   until the user picks another (Settings > Output), and the next meeting
#   stops such a recording as an earlier meeting's.
#   Before the recording starts, meetily-obs-window (obs-meeting-window.py)
#   switches OBS to its "Meetily meeting" scene showing the meeting's window
#   (Google Meet, Zoom), or the whole screen when it finds none; the scene
#   stays selected afterwards (an OBS that streams or runs its virtual camera
#   keeps its scene). If that fails or takes over 15 s, the hook says so in
#   one line and records whatever OBS shows: a meeting's video matters more
#   than its framing, and start must finish within Meetily's 60 s timeout.
# stop: stops OBS's recording if it is recording into this meeting's folder.
#
# Errors exit non-zero with one line on stderr; Meetily logs it and notifies.
#
# Tested against a real OBS by obs-hook-test.sh (nix run .#meetily-obs-hook-test).

die() {
  echo "meetily-obs-hook: $*" >&2
  exit 1
}

config=${XDG_CONFIG_HOME:-$HOME/.config}/obs-studio/plugin_config/obs-websocket/config.json

obs_running() { pgrep -u "$(id -u)" -x 'obs|\.obs-wrapped' >/dev/null; }

check_config() {
  jq -e 'type == "object"' "$config" >/dev/null 2>&1 ||
    die "OBS's WebSocket settings in $config are not a JSON object; left alone. Fix or remove that file."
  # obs-cmd takes the password raw from the URL path, undecoded (see connect_url).
  # Unused only by a server already on without auth: enable_server turns auth on.
  jq -e '(.server_enabled == true and .auth_required == false) or ((.server_password // "") | test("^[A-Za-z0-9._~!$&\\x27()*+,;=:@-]*$"))' "$config" >/dev/null ||
    die "OBS's WebSocket password in $config has a character obs-cmd cannot send (only letters, digits and -._~!\$&'()*+,;=:@ pass). Set another in OBS (Tools > WebSocket Server Settings)."
}

# Turns the server on (auth on) in a config that has it off or is missing.
enable_server() {
  local current='{}' password tmp
  if [[ -e "$config" ]]; then
    check_config
    [[ "$(jq '.server_enabled' "$config")" == true ]] && return 0
    current=$(<"$config")
  fi
  password=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')
  mkdir -p "$(dirname "$config")"
  tmp=$(mktemp "$config.XXXXXX") # 0600: it holds the password
  # first_load false: on a first load OBS replaces the password with its own.
  # The password goes through jq's environment, not its argv (world-readable).
  OBS_HOOK_PASSWORD=$password jq '
      .server_enabled = true | .auth_required = true | .first_load = false
      | .server_port //= 4455 | .alerts_enabled //= false
      | if (.server_password // "") == "" then .server_password = env.OBS_HOOK_PASSWORD else . end' \
    <<<"$current" >"$tmp"
  mv "$tmp" "$config"
}

# obs-cmd reads the address and password from OBS_WEBSOCKET_URL (kept off argv).
connect_url() {
  [[ -e "$config" ]] ||
    die "OBS is running with its WebSocket server off ($config is missing). Turn it on in OBS (Tools > WebSocket Server Settings) or quit OBS."
  check_config
  # The path is the password, empty without auth (obs-cmd needs the slash).
  OBS_WEBSOCKET_URL=$(jq -r '"obsws://localhost:\(.server_port // 4455)/"
      + (if .auth_required == false then "" else .server_password // "" end)' "$config")
  export OBS_WEBSOCKET_URL
}

# wait_for_websocket SECONDS [PID of the OBS just launched]
wait_for_websocket() {
  local deadline=$((SECONDS + $1)) pid=${2:-} status
  until obs-cmd info >/dev/null 2>&1; do
    if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
      status=0
      wait "$pid" || status=$?
      die "OBS exited (status $status) before its WebSocket server answered."
    fi
    ((SECONDS < deadline)) ||
      die "OBS's WebSocket server did not answer within $1 s. In OBS, check Tools > WebSocket Server Settings."
    sleep 1
  done
}

# recording: true while OBS has a recording open, paused ones included; false
# when it has none; an OBS that does not answer fails the hook. (obs-cmd's
# status-active fails alike on paused, inactive and no answer.)
recording() {
  local out
  out=$(obs-cmd recording status 2>&1) || die "OBS did not report its recording status: $out"
  case $out in
    *"Active: true"*) return 0 ;;
    *"Active: false"*) return 1 ;;
    *) die "OBS's recording status is unreadable: $out" ;;
  esac
}

record_directory() {
  local out
  out=$(obs-cmd record-directory get) || die "Cannot read OBS's recording folder."
  sed -n 's/^Current record directory: //p' <<<"$out"
}

# wait_recording true|false: OBS takes a moment to report a start or a stop.
wait_recording() {
  local _ now
  for _ in $(seq 20); do
    if recording; then now=true; else now=false; fi
    [[ "$now" == "$1" ]] && return 0
    sleep 0.5
  done
  return 1
}

[[ -n "${MEETILY_MEETING_DIR:-}" ]] || die "no meeting folder (MEETILY_MEETING_DIR is unset)."
video_dir=$MEETILY_MEETING_DIR/video

case "${1:-}" in
  start)
    pid=""
    if ! obs_running; then
      enable_server
      # Never open a WebSocket server without a password on the user's behalf.
      jq -e '.auth_required != false' "$config" >/dev/null ||
        die "OBS's WebSocket server is set to run without a password ($config); the hook does not open such an OBS itself. Turn on authentication in OBS (Tools > WebSocket Server Settings), or open OBS before the meeting."
      # --multi also skips OBS's unclean-shutdown check, whose Safe Mode
      # dialog would hold the WebSocket server back (no other OBS runs here).
      systemd-run --user --scope --collect --quiet -u "meetily-obs-$$" \
        obs --minimize-to-tray --multi >/dev/null 2>&1 </dev/null &
      pid=$!
    fi
    connect_url
    wait_for_websocket 30 "$pid"
    if recording; then
      # Into another meeting's video/ (a sibling of this meeting's folder):
      # left by a Meetily that died before its stop hook ran.
      folder=$(record_directory)
      if [[ "$folder" == */video && "$folder" != "$video_dir" &&
        "$(dirname "${folder%/video}")" == "$(dirname "$MEETILY_MEETING_DIR")" ]]; then
        obs-cmd recording stop >/dev/null || die "OBS did not stop the recording into $folder; stop it in OBS."
        wait_recording false || die "OBS still reports recording into $folder after the stop; stop it in OBS."
        echo "OBS was still recording an earlier meeting into $folder; stopped it."
      else
        die "OBS is already recording; that recording is left alone and this meeting gets no video."
      fi
    fi
    if [[ ! -d "$MEETILY_MEETING_DIR" ]]; then
      echo "The meeting folder is gone; nothing to record."
      exit 0
    fi
    [[ -d "$video_dir" ]] || mkdir "$video_dir"
    obs-cmd record-directory set "$video_dir" >/dev/null || die "OBS refused $video_dir as its recording folder."
    folder=$(record_directory)
    if [[ "$folder" != "$video_dir" ]]; then
      die "OBS records into a folder of its own (Settings > Output > Recording, Type: Custom Output (FFmpeg)); this meeting gets no video. Use the Standard type."
    fi
    # It reads OBS's address and password from OBS_WEBSOCKET_URL, as obs-cmd does.
    if scene=$(timeout 15 meetily-obs-window 2>&1); then
      echo "$scene"
    else
      (($? == 124)) && scene="Framing the meeting in OBS took over 15 s; stopped it."
      echo "Warning: ${scene//$'\n'/ } Recording what OBS shows."
    fi
    obs-cmd recording start >/dev/null || die "OBS did not start recording."
    wait_recording true ||
      die "OBS accepted the start but is not recording. Check the OBS window (on its first run a setup wizard holds recording back)."
    # Another OBS client may have moved the folder between the check and the start.
    folder=$(record_directory)
    [[ "$folder" == "$video_dir" ]] ||
      die "OBS's recording folder changed to ${folder:-another folder} as the recording started; this meeting's video may be there. Stop it in OBS."
    echo "OBS is recording into $video_dir"
    ;;
  stop)
    if ! obs_running; then
      echo "OBS is not running; nothing to stop."
      exit 0
    fi
    connect_url
    wait_for_websocket 10
    folder=$(record_directory)
    if [[ "$folder" != "$video_dir" ]]; then
      echo "OBS's recording folder is ${folder:-another folder}, not this meeting's; left alone."
      exit 0
    fi
    if recording; then
      obs-cmd recording stop >/dev/null || die "OBS did not stop recording; stop it in OBS."
      wait_recording false || die "OBS still reports recording after the stop; stop it in OBS."
      echo "OBS stopped recording; the video is in $video_dir"
    else
      echo "OBS is not recording; nothing to stop."
    fi
    ;;
  *) die "usage: meetily-obs-hook start|stop" ;;
esac
