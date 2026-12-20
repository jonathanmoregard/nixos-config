set -euo pipefail
export LOCAL_STT_PORT=18765
export LOCAL_STT_GENERAL=http://127.0.0.1:18763
export LOCAL_STT_SWEDISH=http://127.0.0.1:18764
export LOCAL_STT_GENERAL_SHORT=http://127.0.0.1:18762
export LOCAL_STT_SHORT_TIMEOUT=2
export LOCAL_STT_LANGUAGES=sv:no:is,en
# The record-start boost's two side channels: a fake powerprofilesctl that
# records how it was called and then runs the held command like the real
# one, and a hint file in a directory that does not exist yet.
mkdir -p $PWD/bin
export PPD_LOG=$PWD/powerprofilesctl.calls
cat > $PWD/bin/powerprofilesctl <<'EOF'
#!@bash@/bin/bash
echo "$*" >> "$PPD_LOG"
while [ $# -gt 0 ] && [ "$1" != -- ]; do shift; done
shift
exec "$@"
EOF
chmod +x $PWD/bin/powerprofilesctl
export LOCAL_STT_POWERPROFILESCTL=$PWD/bin/powerprofilesctl
# A hold that outlives this whole run, so "one hold at a time" below is a
# property of the router, not of how fast the earlier cases happened to go
# (the wedged-stub case alone takes 20 s of a 30 s hold).
export LOCAL_STT_HOLD_SECONDS=600
hint=$PWD/throttle/foreground-hint
export LOCAL_STT_THROTTLE_HINT=$hint
log=$PWD/asked
fail() { echo "FAIL: $*" >&2; exit 1; }

start_stub() { python3 @stub@ "$1" "$2" "$log.$2" "${3:-0}" > /dev/null 2>&1 & echo $!; }
wait_port() {
  for _ in $(seq 100); do
    python3 -c "import socket; socket.create_connection(('127.0.0.1', $1), 1)" 2>/dev/null && return 0
    sleep 0.1
  done
  fail "nothing listening on $1"
}
ask() { python3 @client@ "$@"; }
asked_count() { if [ -f "$log.$1" ]; then wc -l < "$log.$1"; else echo 0; fi; }

general=$(start_stub 18763 general)
swedish=$(start_stub 18764 swedish)
short=$(start_stub 18762 short)
@routerCommand@ &
router=$!
wait_port 18762; wait_port 18763; wait_port 18764; wait_port 18765

# English: general model only, and the split word comes back whole.
res=$(ask EN-hello)
[ "$(jq -r '.[1].text' <<< "$res")" = "general heard it" ] || fail "English: $res"
[ "$(asked_count swedish)" = 0 ] || fail "English audio reached the Swedish model"

# Detected Swedish: re-transcribed by the Swedish model, prompt passed on.
res=$(ask SV-hej "" "Klaffat, Voquill")
[ "$(jq -r '.[1].text' <<< "$res")" = "swedish heard it" ] || fail "Swedish: $res"
[ "$(tail -1 "$log.swedish" | jq -r '.language')" = sv ] || fail "Swedish model not told sv"
[ "$(tail -1 "$log.swedish" | jq -r '.prompt')" = true ] || fail "prompt not passed to the Swedish model"

# Caller says Swedish: the general model is not asked at all.
before=$(asked_count general)
res=$(ask EN-anything sv)
[ "$(jq -r '.[1].text' <<< "$res")" = "swedish heard it" ] || fail "language=sv: $res"
[ "$(asked_count general)" = "$before" ] || fail "language=sv still asked the general model"

# Caller names another language: no re-routing even if detection would.
res=$(ask SV-hej en)
[ "$(jq -r '.[1].text' <<< "$res")" = "general heard it" ] || fail "language=en re-routed: $res"
[ "$(tail -1 "$log.general" | jq -r '.language')" = en ] || fail "language=en not passed on: $(tail -1 "$log.general")"

# Clip length picks the model: a short clip (most dictation) goes to the
# short-window turbo server, whose 15-second encoder window halves the
# latency for the same words (2026-10-03: 12 real clips; punctuation varied
# on four, a 1-second "test" came back as "testing"). A long
# clip or audio of unknown length goes to the full-window server, since a
# smaller window chunks long audio and wrecks the text; the same server
# cannot serve both, as switching its window costs seconds. Swedish
# re-transcription always uses the full window: Swedish accuracy first.
res=$(ask EN-hello "" "" 3)
[ "$(jq -r '.[1].text' <<< "$res")" = "short heard it" ] || fail "a 3 s clip was not answered by the short-window model: $res"
res=$(ask EN-hello "" "" 20)
[ "$(jq -r '.[1].text' <<< "$res")" = "general heard it" ] || fail "a 20 s clip was not answered by the full-window model: $res"
res=$(ask EN-hello)
[ "$(jq -r '.[1].text' <<< "$res")" = "general heard it" ] || fail "audio of unknown length was not answered by the full-window model: $res"
before=$(asked_count general)
res=$(ask SV-hej "" "" 3)
[ "$(jq -r '.[1].text' <<< "$res")" = "swedish heard it" ] || fail "short Swedish: $res"
[ "$(tail -1 "$log.short" | jq -r '.audio')" = SV-hej ] || fail "a short Swedish clip was not detected by the short-window model: $(tail -1 "$log.short")"
[ "$(asked_count general)" = "$before" ] || fail "a short Swedish clip also went through the full-window general model"

# Narrowed to Swedish and English (LOCAL_STT_LANGUAGES=sv:no:is,en): a clip
# misheard as Portuguese, Swedish likelier than English: the Swedish model.
res=$(ask PTSV-hej "" "" 3)
[ "$(jq -r '.[1].text' <<< "$res")" = "swedish heard it as sv" ] || fail "misheard Swedish: $res"
# English likelier: turbo again, told English.
res=$(ask PTEN-hello "" "" 3)
[ "$(jq -r '.[1].text' <<< "$res")" = "short heard it as en" ] || fail "misheard English: $res"
[ "$(tail -1 "$log.short" | jq -r '.language')" = en ] || fail "misheard English not redone as English: $(tail -1 "$log.short")"
# Neither among the candidates: the first listed, Swedish.
res=$(ask PTXX-x "" "" 3)
[ "$(jq -r '.[1].text' <<< "$res")" = "swedish heard it as sv" ] || fail "no listed language: $res"
# Heard as Icelandic, a look-alike of Swedish: Swedish, not English.
res=$(ask ISEN-nu "" "" 3)
[ "$(jq -r '.[1].text' <<< "$res")" = "swedish heard it as sv" ] || fail "Icelandic look-alike: $res"

# API surface.
[ "$(ask models | jq -r '.data[0].id')" = local-stt ] || fail "model list"
[ "$(ask nofile | jq -r '.[0]')" = 400 ] || fail "request without audio not refused"

# A caller inside a browser: a Tauri app's settings page tests a key from its
# webview (origin tauri://localhost) and sends an Authorization header, so
# the browser asks first with OPTIONS and reads nothing without a CORS
# grant. 2026-10-03 the router answered that OPTIONS with 501 and the
# settings page reported a connection error. The grant is for local
# origins only: a web page from elsewhere gets none.
hdr() { jq -r ".[1].\"$1\" // empty" <<< "$2"; }
res=$(ask preflight tauri://localhost)
[ "$(jq -r '.[0]' <<< "$res")" = 204 ] || fail "CORS preflight from a Tauri webview: $res"
[ "$(hdr access-control-allow-origin "$res")" = "tauri://localhost" ] || fail "preflight does not grant the webview origin: $res"
grep -qi 'authorization' <<< "$(hdr access-control-allow-headers "$res")" || fail "preflight does not allow the Authorization header: $res"
grep -q 'POST' <<< "$(hdr access-control-allow-methods "$res")" || fail "preflight does not allow POST: $res"
res=$(ask models-headers tauri://localhost)
[ "$(hdr access-control-allow-origin "$res")" = "tauri://localhost" ] || fail "model list carries no CORS grant for the webview: $res"
res=$(ask preflight https://example.com)
[ -z "$(hdr access-control-allow-origin "$res")" ] || fail "a foreign web page was granted cross-origin access: $res"

# The settings page's Test button runs the openai npm SDK in that webview,
# and the SDK sends its x-stainless-* telemetry headers next to the key. The
# browser drops the request unless the preflight allows every header the
# page asked for. 2026-10-03 the router allowed only Authorization and
# Content-Type, so the SDK gave up with "Connection error." although the
# model list itself was reachable.
sdk=authorization,content-type,x-stainless-arch,x-stainless-lang,x-stainless-os,x-stainless-package-version,x-stainless-retry-count,x-stainless-runtime,x-stainless-runtime-version,x-stainless-timeout
res=$(ask preflight tauri://localhost "$sdk")
allowed=$(hdr access-control-allow-headers "$res" | tr 'A-Z' 'a-z' | tr -d ' ')
for h in $(tr ',' ' ' <<< "$sdk"); do
  grep -q "\(^\|,\)$h\(,\|$\)" <<< "$allowed" || fail "preflight does not allow the SDK's $h header (allowed: $allowed)"
done

# Record-start boost. A dictation client pings GET /v1/prepare when a recording starts;
# the router answers 204 at once and, for the seconds the transcription is
# about to need, holds the performance power profile (powerprofilesctl
# launch keeps the hold while its child lives; one child at a time) and
# leaves a foreground hint that a hint reader can use to pause background
# units on its next tick. A transcription takes the same hold inline, so
# the gain exists without any ping.
# The transcriptions above already took the hold: one launch whose child
# (600 s here) is still alive, so every request in this block must ride it
# rather than start another.
[ -f "$hint" ] || fail "the transcriptions left no foreground hint at $hint"
[ "$(sort -u "$PPD_LOG")" = "launch -p performance -- sleep 600" ] || fail "the transcriptions did not hold the performance profile: $(cat "$PPD_LOG")"
holds=$(wc -l < "$PPD_LOG")
rm -f "$hint"
res=$(ask prepare /v1/prepare)
[ "$(jq -r '.[0]' <<< "$res")" = 204 ] || fail "GET /v1/prepare: $res"
[ "$(hdr access-control-allow-origin "$res")" = "tauri://localhost" ] || fail "prepare carries no CORS grant for the webview: $res"
[ -f "$hint" ] || fail "prepare left no foreground hint at $hint"
res=$(ask prepare-post /prepare)
[ "$(jq -r '.[0]' <<< "$res")" = 204 ] || fail "POST /prepare: $res"
# An existing, stale hint is re-dated by the next transcription: ai-throttle
# reads the mtime, so a hint that is only ever created would go stale after
# the first dictation.
touch -d @1500 "$hint"
before=$(date +%s)
res=$(ask EN-hello "" "" 3)
[ "$(jq -r '.[1].text' <<< "$res")" = "short heard it" ] || fail "transcription after prepare: $res"
[ -f "$hint" ] || fail "a transcription left no foreground hint"
[ "$(stat -c %Y "$hint")" -ge "$before" ] || fail "a transcription did not re-date the stale hint (mtime $(stat -c %Y "$hint") < $before)"
sleep 0.3
[ "$(wc -l < "$PPD_LOG")" = "$holds" ] || fail "a request while the hold lives started another hold: $(cat "$PPD_LOG")"
# A router with no hold alive: the first prepare starts one, at once.
mkdir -p $PWD/r3
PPD_LOG=$PWD/r3/calls LOCAL_STT_PORT=18767 LOCAL_STT_THROTTLE_HINT=$PWD/r3/hint @routerCommand@ > $PWD/r3/log 2>&1 &
router3=$!
wait_port 18767
res=$(LOCAL_STT_TEST_PORT=18767 ask prepare /v1/prepare)
[ "$(jq -r '.[0]' <<< "$res")" = 204 ] || fail "prepare on a fresh router: $res"
# The 204 does not wait for the hold's child to start; give it a moment.
for _ in $(seq 40); do [ -s $PWD/r3/calls ] && break; sleep 0.05; done
[ "$(cat $PWD/r3/calls)" = "launch -p performance -- sleep 600" ] || fail "a prepare with no hold alive did not start one: $(cat $PWD/r3/calls)"
[ -f $PWD/r3/hint ] || fail "prepare on a fresh router left no hint"
kill "$router3"
# No powerprofilesctl (the lane VM, any machine without power-profiles-daemon):
# prepare still answers 204 and leaves the hint; the journal says so once.
LOCAL_STT_PORT=18766 LOCAL_STT_LANGUAGES= LOCAL_STT_POWERPROFILESCTL=$PWD/no-such-powerprofilesctl \
  LOCAL_STT_THROTTLE_HINT=$PWD/hint2 @routerCommand@ > $PWD/router2.log 2>&1 &
router2=$!
wait_port 18766
res=$(LOCAL_STT_TEST_PORT=18766 ask prepare /v1/prepare)
[ "$(jq -r '.[0]' <<< "$res")" = 204 ] || fail "prepare without powerprofilesctl: $res"
[ -f $PWD/hint2 ] || fail "prepare without powerprofilesctl left no hint"
LOCAL_STT_TEST_PORT=18766 ask prepare /v1/prepare > /dev/null
[ "$(grep -c 'no powerprofilesctl' $PWD/router2.log)" = 1 ] || fail "a missing powerprofilesctl must be logged once: $(cat $PWD/router2.log)"
# LOCAL_STT_LANGUAGES unset: whatever turbo detected stands, not redone.
before=$(asked_count short)
before_general=$(asked_count general)
res=$(LOCAL_STT_TEST_PORT=18766 ask PTEN-hello "" "" 3)
[ "$(jq -r '.[1].text' <<< "$res")" = "short heard it as auto" ] || fail "unrestricted, Portuguese: $res"
[ "$(asked_count short)" = $((before + 1)) ] || fail "unrestricted, a detected language was redone"
[ "$(asked_count general)" = "$before_general" ] || fail "unrestricted, a detected language was redone on the full-window model"
kill "$router2"

# Short-window model wedged (accepts, never answers): the clip is not held
# for the backend's long timeout but handed to the full-window model.
kill "$short"; wait "$short" 2>/dev/null || true
short=$(start_stub 18762 short 60)
wait_port 18762
started=$SECONDS
res=$(ask EN-hello "" "" 3)
[ "$(jq -r '.[1].text' <<< "$res")" = "general heard it" ] || fail "short clip with the short-window model wedged: $res"
[ $((SECONDS - started)) -lt 15 ] || fail "a wedged short-window model held a short clip for $((SECONDS - started)) s"
# A misheard clip redone as English waits out the wedged server once, not
# twice: the redo goes straight to the full-window model.
started_ms=$(date +%s%3N)
res=$(ask PTEN-hello "" "" 3)
elapsed=$(( $(date +%s%3N) - started_ms ))
[ "$(jq -r '.[1].text' <<< "$res")" = "general heard it as en" ] || fail "misheard English with the short-window model wedged: $res"
[ "$(tail -1 "$log.general" | jq -r '.language')" = en ] || fail "misheard English not redone as English: $(tail -1 "$log.general")"
[ "$elapsed" -lt 3500 ] || fail "a misheard clip waited out the wedged short-window model twice (${elapsed} ms, timeout 2 s)"

# Short-window model down: short clips still answered, by the full-window one.
kill "$short"; wait "$short" 2>/dev/null || true
res=$(ask EN-hello "" "" 3)
[ "$(jq -r '.[1].text' <<< "$res")" = "general heard it" ] || fail "short clip with the short-window model down: $res"

# Swedish model down: Swedish audio still answered, by the general model.
kill "$swedish"; wait "$swedish" 2>/dev/null || true
# Turbo already heard Swedish: its text is the answer, not asked for twice.
before=$(asked_count general)
res=$(ask SV-hej)
[ "$(jq -r '.[0]' <<< "$res")" = 200 ] || fail "Swedish with its model down: $res"
[ "$(jq -r '.[1].text' <<< "$res")" = "general heard it" ] || fail "fallback text: $res"
[ "$(asked_count general)" = $((before + 1)) ] || fail "Swedish turbo text redone with the Swedish model down"
res=$(ask EN-anything sv)
[ "$(jq -r '.[1].text' <<< "$res")" = "general heard it" ] || fail "language=sv with its model down: $res"
[ "$(tail -1 "$log.general" | jq -r '.language')" = sv ] || fail "language=sv with its model down not told sv: $(tail -1 "$log.general")"
# Swedish chosen but turbo wrote it out as Portuguese: turbo again, told Swedish.
res=$(ask PTSV-hej)
[ "$(jq -r '.[1].text' <<< "$res")" = "general heard it as sv" ] || fail "misheard Swedish with its model down: $res"
[ "$(tail -1 "$log.general" | jq -r '.language')" = sv ] || fail "misheard Swedish with its model down not redone as Swedish: $(tail -1 "$log.general")"

# General model down: an error the caller can see.
kill "$general"; wait "$general" 2>/dev/null || true
res=$(ask EN-hello)
[ "$(jq -r '.[0]' <<< "$res")" = 502 ] || fail "general model down: $res"

kill "$router"
echo "local-stt: all assertions passed"
touch $out
