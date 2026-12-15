# meetily-actuallyfree-smoke: end-to-end check that detection, the consent
# prompt and recording start are wired together. Packaged by
# overlays/meetily-actuallyfree.nix, which prepends NOTIFYD (the fake
# notification server command), OBS_HOOK (meetily-obs-hook) and HOOKS_JSON
# (meetily-obs-hooks-json, the hooks.json home/meetily.nix installs) to this
# file.
#
# usage: meetily-actuallyfree-smoke [start|skip|quit|term|both] [--models DIR] [--keep]
#
#   start     a fake "zoom" opens the mic; the fake notification server
#             presses "Start recording"; the app must receive the press.
#             Without --models the app then stops at "no transcription
#             model", so the recording itself is only checked with --models.
#   skip      as start, but presses "Skip"; nothing may record.
#   quit      as start, but the recording ends with the tray's Quit; quitting
#             must still run the stop hook, which stops OBS (needs --models).
#   term      as quit, but the app gets SIGTERM, as from systemd at logout or
#             `systemctl --user stop meetily` (needs --models).
#   both      runs skip, then start. With no mode: skip, start, quit, then term.
#   --models  a directory of models (e.g. ~/.local/share/Meetily/models)
#             linked into the throwaway profile; start mode then also requires
#             the recording to start ("Recording started successfully").
#             A ggml-*.bin in it is selected as the Whisper transcription model.
#             The recording also runs the OBS hook from the hooks.json
#             home/meetily.nix installs: real OBS, launched on the Xvfb
#             display in its own systemd user scope, must record video into
#             the meeting folder; the tray menu's Stop Recording (clicked over
#             D-Bus) must run the stop hook, which stops that recording.
#   --keep    keep the throwaway profile and logs (default: kept only on FAIL).
#
# Isolation: HOME and XDG_{DATA,CONFIG,CACHE}_HOME are throwaway, D-Bus is a
# private session bus, the window is on Xvfb. PipeWire is the real one: a
# virtual source "meetily-smoke-mic" is made the default for the run so your
# real microphone is never recorded. System audio (the default output's
# monitor) IS captured while start mode records.
#
# So it refuses to run while your own Meetily is open: its detector would see
# the fake "zoom" (a real prompt, or a real recording with automation on),
# and a recording of yours would hear the silent smoke mic. Quit Meetily (or
# `systemctl --user stop meetily`) first. Nor while OBS runs: the test's hook
# would drive that OBS instead of launching its own.

if [[ "${1:-}" == __display ]]; then
  # Runs under xvfb-run: the app, plus a probe that records the main window's
  # WM_CLASS. Window lists (Cinnamon, GNOME) take the icon from the installed
  # .desktop whose StartupWMClass matches it; the window sets no _NET_WM_ICON.
  # Xvfb has no window manager, so the window is found by title with xwininfo.
  T=$2
  # OBS, which the recording hook launches here, renders with Mesa's
  # software GL on Xvfb.
  export LIBGL_ALWAYS_SOFTWARE=1
  meetily &
  m=$!
  trap 'kill "$m" 2>/dev/null' TERM INT EXIT
  (
    for _ in $(seq 60); do grep -qF "Application setup complete" "$T/meetily.log" && break; sleep 1; done
    sleep 5
    xwininfo -root -tree | grep -oE '0x[0-9a-f]+ "Meetily[^"]*"' | while read -r id _; do
      xprop -id "$id" WM_CLASS
    done
  ) >"$T/window-class.txt" 2>&1 &
  wait "$m"
  exit 0
fi

if [[ "${1:-}" == __inner ]]; then
  # Runs inside dbus-run-session; see run_mode.
  mode=$2 T=$3
  # quit and term record as start does; only how the recording ends differs.
  notify_mode=$mode
  [[ "$mode" == quit || "$mode" == term ]] && notify_mode=start
  "${NOTIFYD[@]}" "$notify_mode" "$T/notify.jsonl" "$T/notifyd.ready" &
  for _ in $(seq 50); do [[ -e "$T/notifyd.ready" ]] && break; sleep 0.1; done
  [[ -e "$T/notifyd.ready" ]] || { echo "fake notification server did not start" >&2; exit 1; }

  RUST_LOG=info xvfb-run -a "$0" __display "$T" >"$T/meetily.log" 2>&1 &
  app=$!
  # The fake meeting app: pw-cat under the name "zoom" holding the mic.
  zoom --record --target meetily-smoke-mic "$T/zoom.wav" >"$T/zoom.log" 2>&1 &
  zoom_pid=$!

  deadline=$((SECONDS + ${SMOKE_TIMEOUT:-90}))
  done_after=""
  while ((SECONDS < deadline)); do
    kill -0 "$app" 2>/dev/null || break
    if [[ -z "$done_after" ]]; then
      if [[ "$mode" == skip ]] && grep -qF "closed without starting (skip)" "$T/meetily.log"; then
        done_after=$((SECONDS + 10)) # watch 10 s for a recording that must not start
      elif [[ "$mode" != skip ]] && grep -qF "Start recording pressed" "$T/meetily.log"; then
        done_after=$((SECONDS + ${MODELS_WAIT:-5}))
      fi
    elif ((SECONDS >= done_after)) || grep -qF "Recording started successfully" "$T/meetily.log"; then
      break
    fi
    sleep 1
  done
  # Which source each recording stream reads, while the app still runs.
  pactl --format=json list sources >"$T/sources.json" 2>/dev/null || true
  pactl --format=json list source-outputs >"$T/source-outputs.json" 2>/dev/null || true
  wait_log() { # wait_log TEXT SECONDS
    local _
    for _ in $(seq "$2"); do grep -qF "$1" "$T/meetily.log" && return 0; sleep 1; done
    return 1
  }
  if grep -qF "Recording started successfully" "$T/meetily.log"; then
    # Video: the recording_started hook gets OBS recording; let it run, then
    # stop the recording from the tray menu, as a user would (quit: quit
    # Meetily from it instead; term: SIGTERM this run's app, as systemd
    # stops it). The app discards a take under 10 s (its whole meeting
    # folder), so run past that.
    wait_log "Lifecycle hook recording_started" 70 && sleep 15
    if [[ "$mode" == term ]]; then
      for p in $(pgrep -x .meetily-wrappe); do
        if grep -qzxF "XDG_CONFIG_HOME=$T/config" "/proc/$p/environ" 2>/dev/null; then
          kill -TERM "$p" 2>/dev/null || true
        fi
      done
    else
      label="Stop Recording"
      [[ "$mode" == quit ]] && label=Quit
      for _ in $(seq 10); do
        "${NOTIFYD[@]}" click "$label" "$T/notify.jsonl" && break
        sleep 1
      done
    fi
    wait_log "Lifecycle hook recording_stopped" 40 || true
  fi
  # The OBS the hook launched: the one on this run's OBS config. Where it
  # ran and whether it still records; then it goes (it outlives Meetily).
  for p in $(pgrep -x .obs-wrapped); do
    if grep -qzxF "XDG_CONFIG_HOME=$T/config" "/proc/$p/environ" 2>/dev/null; then
      echo "$p" >>"$T/obs.pids"
      cat "/proc/$p/cgroup" >>"$T/obs.cgroup"
      OBS_WEBSOCKET_URL="obsws://localhost:4455/$(jq -r .server_password \
        "$T/config/obs-studio/plugin_config/obs-websocket/config.json")" \
        obs-cmd recording status >>"$T/obs-status.txt" 2>&1 || true
      kill "$p" 2>/dev/null || true
      for _ in $(seq 20); do kill -0 "$p" 2>/dev/null || break; sleep 0.5; done
      kill -9 "$p" 2>/dev/null || true
    fi
  done
  kill "$zoom_pid" 2>/dev/null || true
  pkill -TERM -P "$app" 2>/dev/null || true
  kill "$app" 2>/dev/null || true
  wait "$app" 2>/dev/null || true
  pkill -f "$T/notifyd.ready" 2>/dev/null || true
  exit 0
fi

usage() { sed -n '/^# usage:/,/^$/p' "$0" | sed 's/^# \{0,1\}//'; }

modes=(skip start quit term) models="" keep=0
while (($#)); do
  case $1 in
    start | skip | quit | term) modes=("$1") ;;
    both) modes=(skip start) ;;
    --models) models=$(realpath "$2"); shift ;;
    --keep) keep=1 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

# Fails closed: it runs only when the session bus answers that nobody holds
# Meetily's single-instance name AND no Meetily process of this user is
# alive. A bus that cannot be asked, or a stray bus that dbus-send launched
# itself (no session address: it answers "false" for a bus Meetily is not
# on), must not read as "not running".
owner=$(dbus-send --session --print-reply --dest=org.freedesktop.DBus / \
  org.freedesktop.DBus.NameHasOwner string:org.com_meetily_ai.SingleInstance 2>/dev/null || true)
if [[ "$owner" != *"boolean false"* ]] || pgrep -u "$(id -u)" -x '.meetily-wrappe' >/dev/null; then
  echo "meetily-actuallyfree-smoke: your Meetily is running (or the session bus cannot tell);" >&2
  echo "this test would show it a fake call and swap its microphone." >&2
  echo "Quit it (or: systemctl --user stop meetily), then run again." >&2
  exit 2
fi
# The test's hook drives whichever OBS runs: it must launch its own.
if pgrep -u "$(id -u)" -x 'obs|\.obs-wrapped' >/dev/null; then
  echo "meetily-actuallyfree-smoke: OBS is running; the test's Meetily would make it record." >&2
  echo "Quit OBS, then run again." >&2
  exit 2
fi

root=$(mktemp -d /tmp/meetily-smoke.XXXXXX)
results=()
failed=0
check() { # check NAME COMMAND...: PASS when COMMAND succeeds
  local name=$1; shift
  if "$@"; then results+=("PASS  $name"); else results+=("FAIL  $name"); failed=1; fi
}
not() { ! "$@"; }
# The installed .desktop is how a window list finds Meetily's icon: its
# StartupWMClass must be one of the window's WM_CLASS strings, and its Icon
# must exist in the package's hicolor theme.
desktop_matches_window() {
  local share desktop wmclass icon
  # Not readlink -f: bin/meetily is the launcher, a symlink into its own
  # store path; the package's share/ sits next to the package's bin/.
  share=$(dirname "$(command -v meetily)")/../share
  desktop=$(find "$share/applications" -name '*.desktop' -print -quit)
  [[ -n "$desktop" ]] || return 1
  wmclass=$(sed -n 's/^StartupWMClass=//p' "$desktop")
  icon=$(sed -n 's/^Icon=//p' "$desktop")
  [[ -n "$wmclass" && -n "$icon" ]] || return 1
  grep -qF "\"$wmclass\"" "$1" || return 1
  find "$share/icons/hicolor" -name "$icon.png" -print -quit | grep -q .
}
# The launcher's echo canceller (see launcher.sh) runs on the smoke mic under
# its own name, so it never meets a canceller of the user's real Meetily.
aec_source=meetily-smoke-echo-cancel
# A stream of the app reads the canceller's source: the app honours
# MEETILY_PULSE_SOURCE, and the canceller was up.
records_echo_cancelled() {
  local idx
  idx=$(jq -r --arg n "$aec_source" '.[] | select(.name == $n) | .index' "$1/sources.json")
  [[ -n "$idx" ]] || return 1
  jq -e --argjson i "$idx" 'any(.[]; .source == $i)' "$1/source-outputs.json" >/dev/null
}
# The launcher may still be stopping it when the run returns: allow 5 s.
aec_source_gone() {
  local _
  for _ in $(seq 10); do
    pactl list short sources | grep -qF "$aec_source" || return 0
    sleep 0.5
  done
  return 1
}
# OBS's video landed in a video/ folder of a meeting folder Meetily made
# (the one holding Meetily's metadata.json).
video_in_meeting_folder() {
  local video
  while IFS= read -r video; do
    [[ -e "$(dirname "$(dirname "$video")")/metadata.json" ]] && return 0
  done < <(find "$1" -path '*/video/*' -type f -size +0)
  return 1
}
consent_notified() {
  jq -e -s 'any(.[]; .event == "notify"
      and .summary == "Zoom meeting detected"
      and .body == "Transcribe this meeting?"
      and .actions.start_recording == "Start recording"
      and .actions.skip == "Skip")' "$1" >/dev/null
}

old_source=$(pactl get-default-source)
module=$(pactl load-module module-null-sink media.class=Audio/Source/Virtual \
  sink_name=meetily-smoke-mic "sink_properties=device.description=meetily-smoke-mic")
restore() {
  pactl set-default-source "$old_source" 2>/dev/null || true
  pactl unload-module "$module" 2>/dev/null || true
}
trap restore EXIT
trap 'exit 130' INT TERM
pactl set-default-source meetily-smoke-mic

# With a Whisper ggml model in --models, select it as the transcription
# provider, as picking it in Settings would (WhisperModelManager.tsx saves
# provider "localWhisper"). A fresh profile otherwise gets
# provider=parakeet, and start then fails "model not ready". The app writes that
# default only when meeting_minutes.sqlite is missing (first launch). When the
# file exists, it runs its migrations over it: they create tables IF NOT EXISTS
# and add columns, so a DB holding just this table and row is upgraded in place.
seed_whisper() {
  local db=$1 bin model
  bin=$(find -L "$models" -maxdepth 1 -name 'ggml-*.bin' -print -quit)
  [[ -n "$bin" ]] || return 0
  model=$(basename "$bin" .bin); model=${model#ggml-}
  echo "== seeding transcription provider: localWhisper / $model"
  # Same columns as transcript_settings in migrations/20250916100000_initial_schema.sql.
  sqlite3 "$db" "CREATE TABLE transcript_settings (id TEXT PRIMARY KEY,
      provider TEXT NOT NULL, model TEXT NOT NULL, whisperApiKey TEXT,
      deepgramApiKey TEXT, elevenLabsApiKey TEXT, groqApiKey TEXT, openaiApiKey TEXT);
    INSERT INTO transcript_settings (id, provider, model) VALUES ('1', 'localWhisper', '$model');"
}

run_mode() {
  local mode=$1 T="$root/$1"
  mkdir -p "$T"/{home,data,config,cache,bin} "$T/data/Meetily" "$T/data/com.meetily.ai"
  # A copy, not a symlink: PipeWire names the client after /proc/self/exe.
  cp "$(realpath "$(command -v pw-cat)")" "$T/bin/zoom"
  cat >"$T/data/Meetily/meeting_detection.json" <<'JSON'
{"enabled": true, "interval_secs": 2, "meeting_apps": ["zoom"], "ignored_apps": [], "notify": true}
JSON
  cat >"$T/data/com.meetily.ai/onboarding-status.json" <<JSON
{"status": {"version": "1.0", "completed": true, "current_step": 4,
  "model_status": {"parakeet": "downloaded", "summary": "downloaded"},
  "last_updated": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"}}
JSON
  # XDG user dirs, as a desktop session has them: recordings default to
  # Documents/meetily-recordings, which is "./" without this file.
  # shellcheck disable=SC2016 # user-dirs.dirs wants a literal $HOME
  printf 'XDG_DOCUMENTS_DIR="$HOME/Documents"\n' >"$T/config/user-dirs.dirs"
  mkdir -p "$T/home/Documents"
  # The first-run "Meetily records audio" notice, ticked "don't show again";
  # until it is acknowledged the app ignores detected meetings.
  echo '{"permanentlyAcknowledged": true}' >"$T/data/com.meetily.ai/recording-notice.json"
  # The OBS hook: the hooks.json home/meetily.nix installs.
  install -m 644 "$HOOKS_JSON" "$T/data/Meetily/hooks.json"
  # OBS as after its first run: on that run its setup wizard holds recording
  # back. No obs-websocket config: the hook writes one when it launches OBS.
  mkdir -p "$T/config/obs-studio"
  printf '[General]\nFirstRun=true\n' >"$T/config/obs-studio/user.ini"
  if [[ -n "$models" ]]; then
    ln -s "$models" "$T/data/Meetily/models"
    seed_whisper "$T/data/Meetily/meeting_minutes.sqlite"
  fi

  echo "== $mode: running (up to ${SMOKE_TIMEOUT:-90} s) — logs in $T"
  HOME="$T/home" XDG_DATA_HOME="$T/data" XDG_CONFIG_HOME="$T/config" \
    XDG_CACHE_HOME="$T/cache" PATH="$T/bin:$PATH" \
    MEETILY_ECHO_CANCEL_MICS=meetily-smoke-mic MEETILY_ECHO_CANCEL_SOURCE="$aec_source" \
    MODELS_WAIT=$([[ -n "$models" ]] && echo 60 || echo 5) \
    dbus-run-session -- "$0" __inner "$mode" "$T"

  local log="$T/meetily.log" n="$T/notify.jsonl"
  touch "$n"
  touch "$T/window-class.txt" "$T/obs.cgroup" "$T/obs-status.txt"
  check "$mode: window class matches the packaged .desktop, whose icon exists" \
    desktop_matches_window "$T/window-class.txt"
  check "$mode: detector saw the fake zoom on the mic" \
    grep -qF "Meeting app detected: Zoom (zoom)" "$log"
  check "$mode: consent notification with Start recording / Skip" consent_notified "$n"
  if [[ "$mode" == skip ]]; then
    check "skip: app saw the Skip press" \
      grep -qF "Meeting prompt closed without starting (skip)" "$log"
    check "skip: nothing started recording" \
      not grep -qF "Starting recording with default devices" "$log"
    check "skip: OBS was not launched" not test -s "$T/obs.pids"
  else
    check "$mode: app received the Start recording press" \
      grep -qF "Meeting prompt: Start recording pressed" "$log"
    if [[ -n "$models" ]]; then
      check "$mode: recording began" \
        grep -qF "Starting recording with default devices" "$log"
      check "$mode: recording running with the supplied models" \
        grep -qF "Recording started successfully" "$log"
      check "$mode: the mic stream is the launcher's echo-cancelled source" \
        records_echo_cancelled "$T"
      check "$mode: the recording_started hook got OBS recording" \
        grep -qF "Lifecycle hook recording_started \`$OBS_HOOK\` succeeded" "$log"
      if [[ "$mode" == start ]]; then
        check "start: OBS ran in its own meetily-obs-*.scope, outside Meetily's" \
          grep -qE '/meetily-obs-[^/]*\.scope$' "$T/obs.cgroup"
        check "start: tray Stop Recording ran the stop hook, which stopped OBS" \
          grep -qF "Lifecycle hook recording_stopped \`$OBS_HOOK\` stdout: OBS stopped recording" "$log"
        check "start: OBS was not recording after the stop" \
          grep -qF "Active: false" "$T/obs-status.txt"
      elif [[ "$mode" == quit ]]; then
        # OBS goes with the app's Xvfb here; on a desktop it would record on.
        check "quit: tray Quit ran the stop hook, which stopped OBS" \
          grep -qF "Lifecycle hook recording_stopped \`$OBS_HOOK\` stdout: OBS stopped recording" "$log"
      else
        # As quit: OBS goes with the app's Xvfb here.
        check "term: SIGTERM ran the stop hook, which stopped OBS" \
          grep -qF "Lifecycle hook recording_stopped \`$OBS_HOOK\` stdout: OBS stopped recording" "$log"
      fi
      check "$mode: the video file is in the meeting folder" \
        video_in_meeting_folder "$T/home/Documents"
    else
      results+=("SKIP  $mode: recording began (needs --models)")
    fi
  fi
  check "$mode: echo canceller gone after the app exits" aec_source_gone
  # xvfb-run's shell reports a native crash (e.g. inside libonnxruntime) here.
  check "$mode: no panics or crashes" \
    not grep -qE "panicked at|Segmentation fault|core dumped|Aborted" "$log"
}

for m in "${modes[@]}"; do run_mode "$m"; done

echo
i=0
for r in "${results[@]}"; do i=$((i + 1)); printf '%2d. %s\n' "$i" "$r"; done
if ((failed || keep)); then
  echo "logs kept in $root"
else
  rm -r "$root"
fi
exit "$failed"
