# meetily-obs-hook-test: runs meetily-obs-hook (obs-hook.sh) against a real
# OBS, case by case: no OBS config, the user's own recording left alone, an
# unparseable or the user's own WebSocket config, an unclean OBS shutdown, an
# idle OBS of the user's, Custom Output (FFmpeg), a dead Meetily's leftover
# recording, a meeting folder discarded while start waits, a password
# obs-cmd cannot send, a paused meeting recording, a Google Meet window
# framed in the Meetily meeting scene (the whole screen without one), no
# OBS, no meeting folder. Before case P, OBS has no window capture (Xvfb runs
# no window manager), so the hook warns about the scene and records what OBS
# shows. Packaged by overlays/meetily-actuallyfree.nix, which prepends
# OBS_HOOK (meetily-obs-hook) and OBS (the obs the hook launches) to this
# file.
#
# usage: meetily-obs-hook-test [--keep]
#
#   --keep    keep the throwaway folders and logs (default: kept only on FAIL).
#
# Isolation: every case has its own throwaway HOME and XDG_CONFIG_HOME, OBS
# runs on Xvfb and D-Bus is a private session bus. The hook's OBS still runs
# in a scope of your systemd user manager, as it does for Meetily, and its
# WebSocket listens on localhost ports 4455-4463.
#
# So it refuses to run while OBS runs: the hook drives whichever OBS of yours
# runs, and that OBS would get the test's recordings.

if [[ "${1:-}" == __display ]]; then
  # Runs inside dbus-run-session and xvfb-run; see below. A failed step is a
  # FAIL line and the run goes on, so every case reports.
  set +o errexit +o pipefail
  R=$2
  export LIBGL_ALWAYS_SOFTWARE=1 # OBS renders with Mesa's software GL on Xvfb
  fails=0
  ok() { echo "PASS  $1"; }
  bad() { echo "FAIL  $1"; fails=$((fails + 1)); }
  not() { ! "$@"; }
  t() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
  cfg() { echo "$1/config/obs-studio/plugin_config/obs-websocket/config.json"; }
  setup() { # setup CASE -> dirs, FirstRun seeded
    mkdir -p "$R/$1/config/obs-studio" "$R/$1/meeting" "$R/$1/other"
    printf '[General]\nFirstRun=true\n' >>"$R/$1/config/obs-studio/user.ini"
  }
  obs_pid() { # the OBS on case $1's config
    local p
    for p in $(pgrep -x '.obs-wrapped'); do
      grep -qzxF "XDG_CONFIG_HOME=$R/$1/config" "/proc/$p/environ" 2>/dev/null && { echo "$p"; return 0; }
    done
    return 1
  }
  url() { # url CASE
    local c; c=$(cfg "$R/$1")
    echo "obsws://localhost:$(jq -r '.server_port // 4455' "$c")/$(jq -r '.server_password' "$c")"
  }
  active() { OBS_WEBSOCKET_URL=$(url "$1") obs-cmd recording status-active >/dev/null 2>&1; }
  inactive() { OBS_WEBSOCKET_URL=$(url "$1") obs-cmd recording status | grep -q 'Active: false'; }
  paused() { OBS_WEBSOCKET_URL=$(url "$1") obs-cmd recording status | grep -q 'Paused: true'; }
  recdir() { OBS_WEBSOCKET_URL=$(url "$1") obs-cmd record-directory get | sed -n 's/^Current record directory: //p'; }
  hook() { # hook CASE start|stop [MEETING]
    XDG_CONFIG_HOME="$R/$1/config" HOME="$R/$1" MEETILY_MEETING_DIR="${3:-$R/$1/meeting}" \
      "$OBS_HOOK" "$2" >"$R/$1/$2.out" 2>"$R/$1/$2.err" </dev/null
  }
  stop_obs() {
    local p; p=$(obs_pid "$1") || return 0
    for _ in $(seq 20); do inactive "$1" && break; sleep 0.5; done
    kill "$p"; for _ in $(seq 20); do kill -0 "$p" 2>/dev/null || return 0; sleep 0.5; done
    echo "NOTE  OBS $1 ignored TERM; killing"; kill -9 "$p"; sleep 1
  }

  echo "== A: no OBS config, OBS not running"
  setup A
  t "A start exits 0" hook A start
  t "A config: server on, auth on, password set, first_load off" \
    jq -e '.server_enabled == true and .auth_required == true and (.server_password | length) >= 16 and .first_load == false' "$(cfg "$R/A")"
  t "A config is private (0600)" test "$(stat -c %a "$(cfg "$R/A")")" = 600
  pidA=$(obs_pid A); t "A OBS launched" test -n "$pidA"
  t "A OBS runs in its own meetily-obs-*.scope" grep -qE '/meetily-obs-[^/]*\.scope$' "/proc/$pidA/cgroup"
  t "A OBS is recording" active A
  sleep 3
  t "A stop exits 0" hook A stop
  t "A OBS stopped recording" inactive A
  t "A video file in meeting/video" test -n "$(find "$R/A/meeting/video" -type f -size +0 2>/dev/null)"
  t "A nothing else in the meeting folder" test "$(ls -A "$R/A/meeting")" = video
  t "A a second stop exits 0 (nothing recording)" hook A stop
  t "A start with OBS already running exits 0" hook A start "$R/A/other"
  t "A no second OBS launched" test "$(obs_pid A)" = "$pidA"
  t "A OBS is recording again" active A
  t "A stop of that exits 0" hook A stop "$R/A/other"
  t "A stopped" inactive A

  echo "== B: the user's own OBS recording is left alone"
  OBS_WEBSOCKET_URL=$(url A) obs-cmd record-directory set "$R/A" >/dev/null
  OBS_WEBSOCKET_URL=$(url A) obs-cmd recording start >/dev/null
  for _ in $(seq 20); do active A && break; sleep 0.5; done # OBS takes a moment to report the start
  t "B setup: user recording" active A
  t "B start fails while OBS already records" not hook A start "$R/A/meeting"
  t "B start says why on stderr" grep -qi "already recording" "$R/A/start.err"
  t "B stop exits 0" hook A stop "$R/A/meeting"
  t "B the user's recording still runs" active A
  OBS_WEBSOCKET_URL=$(url A) obs-cmd recording stop >/dev/null
  stop_obs A

  echo "== C: unparseable config"
  setup C
  mkdir -p "$(dirname "$(cfg "$R/C")")"; printf '{not json' >>"$(cfg "$R/C")"; cp "$(cfg "$R/C")" "$R/C/orig.json"
  t "C start fails" not hook C start
  t "C stderr names the config" grep -qF "$(cfg "$R/C")" "$R/C/start.err"
  t "C config untouched" cmp -s "$(cfg "$R/C")" "$R/C/orig.json"
  t "C OBS not launched" not obs_pid C

  echo "== D: user's enabled config is never rewritten"
  setup D
  mkdir -p "$(dirname "$(cfg "$R/D")")"
  echo '{"server_enabled": true, "auth_required": true, "server_password": "userpw1234", "server_port": 4456, "first_load": false, "alerts_enabled": true}' >>"$(cfg "$R/D")"
  cp "$(cfg "$R/D")" "$R/D/orig.json"
  t "D start exits 0" hook D start
  t "D config untouched (OBS may re-format it)" cmp -s <(jq -S . "$(cfg "$R/D")") <(jq -S . "$R/D/orig.json")
  t "D recording on the user's port and password" active D
  t "D stop exits 0" hook D stop
  stop_obs D

  echo "== E: a disabled config is turned on, keeping its port and password"
  setup E
  mkdir -p "$(dirname "$(cfg "$R/E")")"
  echo '{"server_enabled": false, "auth_required": false, "server_password": "keepme5678", "server_port": 4457, "alerts_enabled": true, "x": 1}' >>"$(cfg "$R/E")"
  t "E start exits 0" hook E start
  t "E config: on, auth on, port/password/other keys kept" \
    jq -e '.server_enabled == true and .auth_required == true and .server_password == "keepme5678" and .server_port == 4457 and .alerts_enabled == true and .x == 1 and .first_load == false' "$(cfg "$R/E")"
  t "E recording" active E
  t "E stop exits 0" hook E stop
  stop_obs E

  echo "== H: user's enabled config without auth"
  setup H
  mkdir -p "$(dirname "$(cfg "$R/H")")"
  echo '{"server_enabled": true, "auth_required": false, "server_password": "unused", "server_port": 4458, "first_load": false}' >>"$(cfg "$R/H")"
  t "H start without OBS running fails" not hook H start
  t "H stderr says it needs a password" grep -q "without a password" "$R/H/start.err"
  t "H OBS not launched by the hook" not obs_pid H
  ( XDG_CONFIG_HOME="$R/H/config" HOME="$R/H" "$OBS" --minimize-to-tray --multi >/dev/null 2>&1 </dev/null & )
  for _ in $(seq 30); do OBS_WEBSOCKET_URL=obsws://localhost:4458/ obs-cmd info >/dev/null 2>&1 && break; sleep 1; done
  t "H start with the user's OBS open exits 0" hook H start
  t "H recording (no password sent)" env OBS_WEBSOCKET_URL=obsws://localhost:4458/ obs-cmd recording status-active
  t "H stop exits 0" hook H stop
  stop_obs H

  echo "== I: unclean OBS shutdown before the launch"
  setup I
  t "I start exits 0" hook I start
  t "I stop exits 0" hook I stop
  p=$(obs_pid I) && kill -9 "$p"; sleep 1
  t "I start after OBS was killed exits 0 (no safe-mode dialog blocks it)" hook I start
  t "I stop exits 0" hook I stop
  stop_obs I

  echo "== J: an idle OBS of the user's: the hook sets the meeting's folder and leaves it"
  setup J
  mkdir -p "$(dirname "$(cfg "$R/J")")" "$R/J/userdir"
  echo '{"server_enabled": true, "auth_required": true, "server_password": "userpwJ1234", "server_port": 4462, "first_load": false}' >>"$(cfg "$R/J")"
  ( XDG_CONFIG_HOME="$R/J/config" HOME="$R/J" "$OBS" --minimize-to-tray --multi >/dev/null 2>&1 </dev/null & )
  for _ in $(seq 30); do OBS_WEBSOCKET_URL=$(url J) obs-cmd info >/dev/null 2>&1 && break; sleep 1; done
  OBS_WEBSOCKET_URL=$(url J) obs-cmd record-directory set "$R/J/userdir" >/dev/null
  t "J start exits 0" hook J start
  t "J recording into the meeting" test "$(recdir J)" = "$R/J/meeting/video"
  sleep 2
  t "J stop exits 0" hook J stop
  t "J the folder stays the meeting's after the stop" test "$(recdir J)" = "$R/J/meeting/video"
  stop_obs J

  echo "== K: Custom Output (FFmpeg) ignores the folder: no video, said loudly"
  setup K
  mkdir -p "$R/K/config/obs-studio/basic/profiles/Untitled" "$R/K/ffdir"
  printf '[Basic]\nProfile=Untitled\nProfileDir=Untitled\n' >>"$R/K/config/obs-studio/user.ini"
  printf '[General]\nName=Untitled\n[Output]\nMode=Advanced\n[AdvOut]\nRecType=FFmpeg\nRecFilePath=%s\nFFOutputToFile=true\nFFFilePath=%s\nFFFormat=mp4\nFFFormatMimeType=video/mp4\nFFExtension=mp4\nFFVEncoderId=27\nFFVEncoder=libx264\nFFAEncoderId=86018\nFFAEncoder=aac\n' \
    "$R/K/advdir" "$R/K/ffdir" >"$R/K/config/obs-studio/basic/profiles/Untitled/basic.ini"
  t "K start fails" not hook K start
  t "K stderr names Custom Output (FFmpeg)" grep -qF "Custom Output (FFmpeg)" "$R/K/start.err"
  t "K OBS is not recording" inactive K
  t "K the FFmpeg folder got no file" test -z "$(ls -A "$R/K/ffdir")"
  stop_obs K
  t "K the FFmpeg folder setting is unchanged" grep -qxF "FFFilePath=$R/K/ffdir" "$R/K/config/obs-studio/basic/profiles/Untitled/basic.ini"

  echo "== L: Meetily died mid-recording: its OBS recording is stopped and the next meeting records"
  setup L
  mkdir -p "$R/L/m1" "$R/L/m2" "$R/L/m3" "$R/L/user/x/video"
  t "L start m1 exits 0" hook L start "$R/L/m1"
  sleep 2 # Meetily dies here: m1's stop never runs
  t "L start m2 exits 0" hook L start "$R/L/m2"
  t "L OBS records into m2/video" test "$(recdir L)" = "$R/L/m2/video"
  t "L OBS is recording" active L
  t "L m1's video was kept" test -n "$(find "$R/L/m1/video" -type f -size +0 2>/dev/null)"
  sleep 2
  t "L stop m2 exits 0" hook L stop "$R/L/m2"
  t "L m2 video file" test -n "$(find "$R/L/m2/video" -type f -size +0 2>/dev/null)"
  OBS_WEBSOCKET_URL=$(url L) obs-cmd record-directory set "$R/L/user/x/video" >/dev/null
  OBS_WEBSOCKET_URL=$(url L) obs-cmd recording start >/dev/null
  for _ in $(seq 20); do active L && break; sleep 0.5; done
  t "L setup: user recording into a video/ folder outside the recordings root" active L
  t "L start m3 fails: that recording is left alone" not hook L start "$R/L/m3"
  t "L the user's recording still runs" active L
  t "L into the user's folder" test "$(recdir L)" = "$R/L/user/x/video"
  OBS_WEBSOCKET_URL=$(url L) obs-cmd recording stop >/dev/null
  stop_obs L

  echo "== M: Meetily discards the meeting folder while start still waits for OBS"
  setup M
  hook M start &
  hp=$!
  for _ in $(seq 80); do obs_pid M >/dev/null && break; sleep 0.25; done
  t "M setup: OBS launched, start still waiting" kill -0 "$hp"
  rm -r "$R/M/meeting"
  hook M stop # Meetily's stop hook runs as the app discards the meeting
  rc=0; wait "$hp" || rc=$?
  t "M start exits 0" test "$rc" = 0
  t "M start says the meeting folder is gone" grep -q "meeting folder is gone" "$R/M/start.out"
  t "M the meeting folder is not recreated" test ! -e "$R/M/meeting"
  t "M OBS is not recording" inactive M
  stop_obs M

  echo "== N: a password obs-cmd cannot send fails at once, before OBS is launched"
  setup N
  mkdir -p "$(dirname "$(cfg "$R/N")")"
  echo '{"server_enabled": true, "auth_required": true, "server_password": "pw#1/x", "server_port": 4463, "first_load": false}' >>"$(cfg "$R/N")"
  cp "$(cfg "$R/N")" "$R/N/orig.json"
  t0=$SECONDS
  t "N start fails" not hook N start
  t "N start fails within 5 s" test $((SECONDS - t0)) -lt 5
  t "N stderr names the password" grep -qi "password" "$R/N/start.err"
  t "N OBS not launched" not obs_pid N
  t "N config untouched" cmp -s "$(cfg "$R/N")" "$R/N/orig.json"
  stop_obs N
  echo '{"server_enabled": false, "auth_required": false, "server_password": "pw#1/x", "server_port": 4463}' >"$(cfg "$R/N")"
  cp "$(cfg "$R/N")" "$R/N/orig.json"
  t "N server off, auth off: start fails" not hook N start
  t "N server off, auth off: OBS not launched" not obs_pid N
  t "N server off, auth off: config untouched" cmp -s "$(cfg "$R/N")" "$R/N/orig.json"
  stop_obs N

  echo "== O: a meeting recording paused in OBS is still stopped"
  setup O
  t "O start exits 0" hook O start
  sleep 2
  OBS_WEBSOCKET_URL=$(url O) obs-cmd recording pause >/dev/null
  for _ in $(seq 20); do paused O && break; sleep 0.5; done
  t "O setup: recording paused" paused O
  t "O stop exits 0" hook O stop
  t "O stop says it stopped" grep -q "OBS stopped recording" "$R/O/stop.out"
  t "O OBS stopped recording" inactive O
  t "O video file in meeting/video" test -n "$(find "$R/O/meeting/video" -type f -size +0 2>/dev/null)"
  stop_obs O

  echo "== P: a Google Meet window: OBS records it in the Meetily meeting scene; with none, the screen"
  setup P
  # Classed as Firefox (WM_CLASS "Navigator", "firefox"): the Meet rule is for browser windows only.
  xterm -name Navigator -class firefox -T "Meet - abc-defg-hij" -e sleep 600 &
  xtP=$!
  widP=
  for _ in $(seq 40); do
    widP=$(xwininfo -name "Meet - abc-defg-hij" 2>/dev/null | sed -n 's/.*Window id: \(0x[0-9a-f]*\).*/\1/p')
    [[ -n "$widP" ]] && break
    sleep 0.25
  done
  t "P setup: the Meet window is up" test -n "$widP"
  # What a window manager sets (Xvfb runs none): OBS's window capture loads
  # only with _NET_SUPPORTING_WM_CHECK, and lists windows from _NET_CLIENT_LIST.
  xprop -id "$widP" -f _NET_SUPPORTING_WM_CHECK 32c -set _NET_SUPPORTING_WM_CHECK "$((widP))"
  xprop -root -f _NET_SUPPORTING_WM_CHECK 32c -set _NET_SUPPORTING_WM_CHECK "$((widP))"
  xprop -root -f _NET_CLIENT_LIST 32c -set _NET_CLIENT_LIST "$((widP))"
  collP() { find "$R/P/config/obs-studio/basic/scenes" -name '*.json' | head -1; }
  itemP() { # itemP SOURCE JQ-TEST: on the item in "Meetily meeting" of the collection OBS saved on quit
    jq -e --arg s "$1" ".sources[] | select(.name == \"Meetily meeting\") | .settings.items[] | select(.name == \$s) | $2" "$(collP)" >/dev/null
  }
  t "P start exits 0" hook P start
  t "P start names the meeting window" grep -q "OBS records the meeting window $((widP))" "$R/P/start.out"
  t "P OBS's program scene is Meetily meeting" test "$(OBS_WEBSOCKET_URL=$(url P) obs-cmd scene current)" = "Current scene: Meetily meeting"
  t "P OBS is recording" active P
  sleep 2
  t "P stop exits 0" hook P stop
  t "P video file in meeting/video" test -n "$(find "$R/P/meeting/video" -type f -size +0 2>/dev/null)"
  stop_obs P
  t "P capture_window: the window's decimal id, no title or class" \
    test "$(jq -c '.sources[] | select(.name == "Meetily meeting window") | .settings.capture_window' "$(collP)")" = "\"$((widP))\\r\\n\\r\\n\""
  t "P the window item is shown, fitted to the canvas (OBS_BOUNDS_SCALE_INNER)" itemP "Meetily meeting window" '.visible == true and .bounds_type == 2 and .bounds.x > 0'
  t "P the screen item is hidden" itemP "Meetily screen" '.visible == false'
  xprop -root -remove _NET_CLIENT_LIST
  mkdir -p "$R/P/m2"
  t "P no meeting window: start exits 0" hook P start "$R/P/m2"
  t "P no meeting window: start says it records the whole screen" grep -q "whole screen" "$R/P/start.out"
  sleep 2
  t "P no meeting window: stop exits 0" hook P stop "$R/P/m2"
  stop_obs P
  t "P no meeting window: the screen item is shown, fitted" itemP "Meetily screen" '.visible == true and .bounds_type == 2'
  t "P no meeting window: the window item is hidden" itemP "Meetily meeting window" '.visible == false'
  kill "$xtP"

  echo "== F: stop with no OBS running"
  setup F
  t "F stop exits 0" hook F stop
  t "F OBS not launched" not obs_pid F

  echo "== G: no meeting folder"
  setup G
  t "G start without MEETILY_MEETING_DIR fails" not env -u MEETILY_MEETING_DIR XDG_CONFIG_HOME="$R/G/config" "$OBS_HOOK" start
  t "G unknown argument fails" not env MEETILY_MEETING_DIR="$R/G/meeting" XDG_CONFIG_HOME="$R/G/config" "$OBS_HOOK" bogus

  echo; echo "failures: $fails"
  exit "$fails"
fi

usage() { sed -n '/^# usage:/,/^$/p' "$0" | sed 's/^# \{0,1\}//'; }

keep=0
while (($#)); do
  case $1 in
    --keep) keep=1 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

# A recording in the user's Meetily would start its hook against the test's OBS.
if pgrep -u "$(id -u)" -x '\.meetily-wrappe' >/dev/null; then
  echo "meetily-obs-hook-test: your Meetily is running; its recordings would drive the test's OBS. Quit it (or: systemctl --user stop meetily), then run again." >&2
  exit 2
fi
if pgrep -u "$(id -u)" -x 'obs|\.obs-wrapped' >/dev/null; then
  echo "meetily-obs-hook-test: OBS is running; the hook would drive it. Quit OBS, then run again." >&2
  exit 2
fi

root=$(mktemp -d /tmp/meetily-obs-hook-test.XXXXXX)
failed=0
dbus-run-session -- xvfb-run -a "$0" __display "$root" || failed=1
if ((failed || keep)); then
  echo "logs kept in $root"
else
  rm -r "$root"
fi
exit "$failed"
