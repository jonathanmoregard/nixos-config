fail() { echo "FAIL: $*"; for f in out.txt err.txt library.log; do [ -f "$f" ] && cat "$f"; done; exit 1; }

export HOME="$PWD/home"
mkdir -p "$HOME" config guides site zims broken
echo '{ services.example.enable = true; }' > config/configuration.nix
echo '<html><head><title>t</title><script>var hidden = "quillfeather-in-script";</script></head>
  <body><h1>Pens</h1><p>A quillfeather pen is cut from a goose feather.</p></body></html>' > guides/pens.html

# A real archive, built here, plus a damaged copy beside it.
echo '<html><head><title>Antennas</title></head><body><h1>Antennas</h1>
  <p>A cantenna is a directional waveguide antenna made from a tin can.</p>
  <script>var hidden = "scripttext";</script></body></html>' > site/antenna.html
echo '<html><head><title>Home</title></head><body><a href="antenna.html">Antennas</a></body></html>' > site/index.html
python3 @illustration@ site/icon.png
zimwriterfs --welcome=index.html --illustration=icon.png --language=eng --title=Fixture \
  --description=fixture --creator=test --publisher=test --name fixture_en site zims/fixture_en_2026-01.zim > /dev/null \
  || fail "could not build the fixture archive"
head -c 20000 zims/fixture_en_2026-01.zim > zims/damaged.zim
head -c 20000 zims/fixture_en_2026-01.zim > broken/damaged.zim

if OFFLINE_AI_ZIM_DIR="$PWD/broken" @libraryServe@/bin/offline-ai-library-serve 2> broken.log; then
  fail "the library server started with no readable archive"
fi
grep -q 'no readable .zim archive' broken.log || fail "no message when no archive is readable"

library_port=$(python3 @freePort@)
OFFLINE_AI_ZIM_DIR="$PWD/zims" OFFLINE_AI_LIBRARY_PORT="$library_port" \
  @libraryServe@/bin/offline-ai-library-serve > library.log 2>&1 &
library_pid=$!
python3 @stub@ port results.json &
stub_pid=$!
trap 'kill $stub_pid $library_pid 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do [ -s port ] && break; sleep 0.1; done
[ -s port ] || fail "stub server did not start"

export OFFLINE_AI_URL="http://127.0.0.1:$(cat port)"
export OFFLINE_AI_LIBRARY_URL="http://127.0.0.1:$library_port"
export OFFLINE_AI_CONFIG_ROOT="$PWD/config"
export OFFLINE_AI_DOC_DIRS="guides=$PWD/guides"

ready=""
for _ in $(seq 1 50); do
  if @offlineAi@/bin/offline-ai status 2> /dev/null | grep -q 'Fixture'; then ready=1; break; fi
  sleep 0.2
done
[ -n "$ready" ] || fail "the library server did not come up with the fixture archive"
grep -q 'skipping unreadable archive: .*damaged.zim' library.log || fail "the damaged archive was not skipped"

@offlineAi@/bin/offline-ai "open a port" > out.txt 2> err.txt || fail "offline-ai exited non-zero"

grep -q 'STUB FINAL ANSWER' out.txt || fail "final answer did not reach stdout"
jq -e '.role == "user" and (.content | contains("big_files") and contains("Those are your tools"))' results.json.last > /dev/null \
  || fail "an answer giving a tool as a shell command was not sent back: $(cat results.json.last 2>/dev/null)"
[ "$(jq length results.json)" = 10 ] || fail "expected ten tool results to reach the model"
[ -f config/configuration.nix ] || fail "big_files with path -delete deleted files in the working directory"
jq -e '.[0] | contains("networking.firewall.allowedTCPPorts") and contains("type:")' results.json > /dev/null \
  || fail "option lookup did not return the deployed option reference"
jq -e '.[1] | contains("outside the readable roots")' results.json > /dev/null \
  || fail "a read outside the allowed roots was not refused"
jq -e '.[1] | contains("root:") | not' results.json > /dev/null \
  || fail "file content from outside the allowed roots reached the model"
jq -e '.[2] | contains("unknown tool")' results.json > /dev/null \
  || fail "an unknown tool name was not reported back"
jq -e '.[3] | contains("article: fixture_en_2026-01/antenna.html")' results.json > /dev/null \
  || fail "library search did not return the article: $(jq '.[3]' results.json)"
jq -e '.[4] | contains("directional waveguide") and (contains("scripttext") | not)' results.json > /dev/null \
  || fail "article text was not returned as visible text only: $(jq '.[4]' results.json)"
jq -e '.[5] | contains("not an article path")' results.json > /dev/null \
  || fail "an article path leaving the library was not refused: $(jq '.[5]' results.json)"
jq -e '.[6] | contains("guides/pens.html") and contains("goose feather") and (contains("in-script") | not)' results.json > /dev/null \
  || fail "the HTML document was not searchable by its visible text: $(jq '.[6]' results.json)"

jq -e '.[7] | contains("already made this exact call")' results.json > /dev/null \
  || fail "a repeated identical tool call was run again: $(jq '.[7]' results.json)"

jq -e '.[8] | contains("not a manual section")' results.json > /dev/null \
  || fail "an option-like manual section reached man: $(jq '.[8]' results.json)"

# --- a medical answer must cite a stored reference the tools returned:
# without one it is sent back once, and if it still names none it is
# marked NOT VERIFIED; with one it goes through untouched.
echo '<html><head><title>Burns</title></head><body><h1>Burns</h1>
  <p>Cool a burn under cool running water for 20 minutes.</p></body></html>' > guides/burns.html
for mode in nocite cite exhaust; do
  rm -f cite_port
  python3 @citeStub@ cite_port "$mode" "$PWD/cite-$mode.log" &
  cite_pid=$!
  for _ in $(seq 1 50); do [ -s cite_port ] && break; sleep 0.1; done
  OFFLINE_AI_URL="http://127.0.0.1:$(cat cite_port)" @offlineAi@/bin/offline-ai "how do I treat a burn" \
    > "cite-$mode.out" 2> "cite-$mode.err" || { cat "cite-$mode.err"; fail "the burn question ($mode) failed"; }
  kill $cite_pid
done
[ "$(grep -c '"role": "user"' cite-cite.log)" = 0 ] || fail "a cited medical answer was sent back"
if grep -q 'NOT VERIFIED' cite-cite.out; then fail "a cited medical answer was marked not verified"; fi
grep -q 'NOT VERIFIED' cite-nocite.out || { cat cite-nocite.out; fail "an uncited medical answer was not marked"; }
grep -q 'revising: a medical or electrical answer' cite-nocite.out || fail "an uncited medical answer was not sent back first"
grep -q 'burns' cite-nocite.out || fail "the warning does not name the reference that was retrieved"
# The answer forced out after the step limit goes through the same gate:
# it is the one most likely to be uncited, and it must not pass as checked.
grep -q 'Stop looking things up' cite-exhaust.log || fail "the exhaust stub was never forced to answer: $(cat cite-exhaust.log)"
grep -q 'NOT VERIFIED' cite-exhaust.out || { cat cite-exhaust.out; fail "an uncited answer forced after the step limit was not marked"; }
if grep -q 'revising: a medical or electrical answer' cite-exhaust.out; then fail "the forced answer was sent back although no steps were left"; fi

# --- the gate's own rules, on the functions themselves.
python3 @citeUnit@ "$(grep -o '/nix/store/[^ ]*-offline-ai.py' @offlineAi@/bin/offline-ai | head -1)" \
  || fail "citation rules"

# --- search_config reaches the shell scripts kept in .sh files beside the
# .nix that reads them, not only the .nix files.
printf 'WEDGE_THRESHOLD=2\n' > config/watchdog.sh
python3 -I - "$(grep -o '/nix/store/[^ ]*-offline-ai.py' @offlineAi@/bin/offline-ai | head -1)" <<'PY' \
  || fail "search_config does not search .sh files"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("offline_ai", sys.argv[1])
oai = importlib.util.module_from_spec(spec)
spec.loader.exec_module(oai)
sys.exit(0 if "watchdog.sh:1:" in oai.search_config("WEDGE_THRESHOLD") else 1)
PY
rm config/watchdog.sh

# --- tool output is budgeted so a long conversation stays inside the
# model's context: one result is capped, and its tail says how much was
# left out and what to do; once the retained results exceed the budget
# the oldest give way to a stub naming the call, the newest stay whole
# and the model's own turns are untouched; a reply cut off by the context
# limit (empty, finish_reason "length") is said so on both streams, and
# the run exits 2 rather than 0 with nothing to show.
seq -f 'filler line %g: the quick brown fox jumps over the lazy dog, again and again' 1 600 > config/big.nix
rm -f budget_port budget.log
python3 @budgetStub@ budget_port "$PWD/budget.log" &
budget_pid=$!
for _ in $(seq 1 50); do [ -s budget_port ] && break; sleep 0.1; done
rc=0
OFFLINE_AI_URL="http://127.0.0.1:$(cat budget_port)" OFFLINE_AI_TOOL_BUDGET_CHARS=9000 \
  @offlineAi@/bin/offline-ai "read the big file" > budget.out 2> budget.err || rc=$?
kill $budget_pid
[ "$(wc -l < budget.log)" = 4 ] || { cat budget.err; fail "expected four model turns in the budget scenario, got $(wc -l < budget.log)"; }
first=$(sed -n 2p budget.log | jq '[.[] | select(.role == "tool")][0].content')
jq -e 'length < 6200 and contains("1: filler line 1:") and (contains("filler line 200:") | not)
       and contains("more characters not shown") and contains("narrower")' <<< "$first" > /dev/null \
  || fail "a long tool result was not capped with a tail saying what was left out: $(tail -c 300 <<< "$first")"
header="$PWD/config/big.nix (lines 1-200 of 600)"
body=$(python3 -c 'print(sum(len(f"{i}: filler line {i}: the quick brown fox jumps over the lazy dog, again and again") + 1 for i in range(1, 201)) - 1)')
omitted=$(jq -r 'capture("(?<n>[0-9]+) more characters not shown").n' <<< "$first")
[ "$((6000 + omitted))" = "$((${#header} + 1 + body))" ] \
  || fail "the tail miscounts what was left out: 6000 kept + $omitted omitted != $((${#header} + 1 + body))"
tools=$(sed -n 4p budget.log | jq '[.[] | select(.role == "tool")]')
jq -e 'length == 3' <<< "$tools" > /dev/null || fail "expected three tool results in the fourth request"
jq -e '.[0].content | startswith("[read_file") and contains("big.nix") and contains("start=1")
       and contains("dropped to save context") and (contains("filler line") | not)' <<< "$tools" > /dev/null \
  || fail "the oldest tool result over the budget was not replaced by a stub naming the call: $(jq '.[0].content' <<< "$tools")"
jq -e '.[1].content | contains("start=201") and contains("dropped to save context") and (contains("filler line") | not)' <<< "$tools" > /dev/null \
  || fail "the second-oldest tool result over the budget was not dropped: $(jq '.[1].content | .[:200]' <<< "$tools")"
jq -e '.[2].content | contains("401: filler line 401:") and contains("more characters not shown")' <<< "$tools" > /dev/null \
  || fail "the newest tool result was not kept whole: $(jq '.[2].content | .[:200]' <<< "$tools")"
sed -n 4p budget.log | jq -e '[.[] | select(.role == "assistant")] | length == 3 and all(.tool_calls | length == 1)' > /dev/null \
  || fail "the model's own turns did not stay intact"
[ "$rc" = 2 ] || { cat budget.out budget.err; fail "a reply cut off by the context limit exited $rc, not 2"; }
grep -qi 'cut off' budget.out || { cat budget.out; fail "stdout does not say the answer was cut off"; }
grep -qi 'narrower' budget.out || fail "stdout does not say what to try after a cut-off answer"
grep -qi 'context' budget.err || { cat budget.err; fail "no notice on stderr about the context limit"; }

# --- archive fetcher, against a local mirror
mkdir -p mirror fetched
head -c 300000 /dev/urandom > mirror/good_2026-01.zim
head -c 300000 /dev/urandom > mirror/corrupt_2026-01.zim
head -c 300000 /dev/urandom > mirror/short_2026-01.zim
(cd mirror && sha256sum short_2026-01.zim > short_2026-01.zim.sha256)
(cd mirror && sha256sum good_2026-01.zim > good_2026-01.zim.sha256)
echo "$(printf '0%.0s' $(seq 1 64))  corrupt_2026-01.zim" > mirror/corrupt_2026-01.zim.sha256
python3 @mirror@ mirror_port "$PWD/mirror" "$PWD/mirror.log" &
mirror_pid=$!
trap 'kill $stub_pid $library_pid $mirror_pid 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do [ -s mirror_port ] && break; sleep 0.1; done
[ -s mirror_port ] || fail "mirror did not start"
base="http://127.0.0.1:$(cat mirror_port)"
{
  echo "- {id: good, type: kiwix, title: Good, fetch: core, size: 300K, url: \"$base/good_2026-01.zim\"}"
  echo "- {id: corrupt, type: kiwix, title: Corrupt, fetch: core, size: 300K, url: \"$base/corrupt_2026-01.zim\"}"
  echo "- {id: optional, type: kiwix, title: Optional, fetch: optional, url: \"$base/missing_2026-01.zim\"}"
  echo "- {id: short, type: kiwix, title: Short, fetch: core, url: \"$base/short_2026-01.zim\"}"
  echo "- {id: byhand, type: kiwix, title: By hand, url: \"\"}"
  echo "- {id: book, type: pdf, title: Not an archive, url: \"$base/book.pdf\"}"
} > sources.yaml
export OFFLINE_AI_SOURCES="$PWD/sources.yaml" OFFLINE_AI_ZIM_DIR="$PWD/fetched"

# A third of the good archive is already there from an interrupted run.
head -c 100000 mirror/good_2026-01.zim > fetched/good_2026-01.zim.part

if @offlineAi@/bin/offline-ai library fetch > fetch.log 2>&1; then
  cat fetch.log; fail "the fetcher reported success although one archive is corrupt"
fi
cmp -s mirror/good_2026-01.zim fetched/good_2026-01.zim \
  || { cat fetch.log mirror.log; fail "the good archive was not fetched intact"; }
grep -q 'good_2026-01.zim range=bytes=100000-' mirror.log \
  || { cat mirror.log; fail "the partial download was restarted instead of continued"; }
if ls fetched | grep -q corrupt; then ls fetched; fail "a corrupted download was left in the archive folder"; fi
if grep -q 'missing_2026-01' mirror.log; then fail "an optional archive was fetched without --all"; fi
if grep -q 'book.pdf' mirror.log; then fail "a non-archive source was fetched"; fi
[ "$(stat -c %s fetched/short_2026-01.zim.part 2>/dev/null)" = 40000 ] \
  || { ls -l fetched; cat fetch.log; fail "a dropped connection lost the bytes that had arrived"; }
[ ! -e fetched/short_2026-01.zim ] || fail "an incomplete archive was put in place"
grep -q 'short_2026-01.zim: connection ended' fetch.log || { cat fetch.log; fail "a dropped connection was not reported"; }

# --- offline-AI mode, with systemctl replaced by a fake. The deployed
# script is run directly: the wrapper would put the real systemctl first.
script=$(grep -o '/nix/store/[^ ]*-offline-ai.py' @offlineAi@/bin/offline-ai | head -1)
[ -n "$script" ] || fail "could not find the script in the wrapper"
mkdir -p fakebin mode/system mode/user
ln -s @fakeSystemctl@ fakebin/systemctl
ln -s @fakeBusctl@ fakebin/busctl
ln -s @fakeSystemdRun@ fakebin/systemd-run
export FAKE_STATE="$PWD/mode"
python3 @modeStub@ mode_port "$PWD/mode" &
mode_pid=$!
trap 'kill $stub_pid $library_pid $mirror_pid $mode_pid 2>/dev/null || true' EXIT
for _ in $(seq 1 50); do [ -s mode_port ] && break; sleep 0.1; done
reset_units() {
  rm -rf mode/system mode/user mode/calls mode/healthy mode/marker mode/marker-coder mode/gated; mkdir -p mode/system mode/user mode/gated
  touch mode/system/a.timer mode/system/b.service mode/user/d.service   # c.service is not running
  touch mode/gated/d.service mode/gated/b.service   # these carry ConditionPathExists=!marker
}
mode() {
  env PATH="$PWD/fakebin:$PATH" XDG_RUNTIME_DIR="$PWD/run" \
    OFFLINE_AI_URL="http://127.0.0.1:$(cat mode_port)" OFFLINE_AI_LIBRARY_URL="http://127.0.0.1:9" \
    OFFLINE_AI_UNIT=offline-ai-llm.service OFFLINE_AI_MODEL="${MODE_MODEL:-}" \
    OFFLINE_AI_MODE_MARKER="$PWD/mode/marker" OFFLINE_AI_RESERVATION=memory-reserve-offline-ai.service \
    OFFLINE_AI_READY_TIMEOUT="${MODE_READY:-900}" \
    OFFLINE_AI_EVICT_SYSTEM="a.timer b.service" OFFLINE_AI_EVICT_USER="c.service d.service" \
    OFFLINE_AI_MEMINFO="$PWD/meminfo" OFFLINE_AI_SWAPS="$PWD/swaps" OFFLINE_AI_SYS_BLOCK="$PWD/sysblock" \
    OFFLINE_AI_USER_CGROUP="$PWD/cg/user@1000.service" \
    OFFLINE_AI_CGROUP_ROOT="$PWD/cg" OFFLINE_AI_PROC="$PWD/proc" \
    python3 "$script" "$@"
}
calls() { grep -E ' (stop|start) ' mode/calls | tr '\n' ';'; }
# A user manager's cgroup tree: a desktop application, a large agent job,
# a mid-sized service and a small one. Plenty of memory unless a scenario
# says otherwise. No process in /proc holds GPU memory yet.
export FAKE_CGROUP="$PWD/cg" FAKE_MEMINFO="$PWD/meminfo"
cgroup() {  # cgroup <path under the manager> <MiB in RAM>
  mkdir -p "cg/user@1000.service/$1"
  echo "$(($2 * 1048576))" > "cg/user@1000.service/$1/memory.current"
  echo 0 > "cg/user@1000.service/$1/cgroup.freeze"
}
cgroup app.slice/app-chrome-1.scope 4096
cgroup app.slice/run-p1-i2.scope 3072
cgroup app.slice/mid.service 1024
cgroup app.slice/small.service 100
cgroup session.slice/compositor.service 8192   # the desktop session itself: never
mkdir -p proc
echo "MemAvailable:   99999999 kB" > meminfo

reset_units
mode "is the disk full" > mode.out 2> mode.err || { cat mode.out mode.err; fail "a conversation in offline-AI mode failed"; }
grep -q 'MODE ANSWER' mode.out || fail "no answer in offline-AI mode"
expected="system stop a.timer;system stop b.service;user stop d.service;user start offline-ai-llm.service;user start offline-ai-library.service;user stop offline-ai-library.service;user stop offline-ai-llm.service;user start d.service;system start b.service;system start a.timer;"
[ "$(calls)" = "$expected" ] || { cat mode.err; fail "mode switch order wrong: $(calls)"; }
[ ! -e run/offline-ai/evicted.json ] || fail "the record of stopped units survived a clean return to default mode"

reset_units
mode up > up.out 2>&1 || { cat up.out; fail "offline-ai up failed"; }
grep -q 'mode: offline-AI, stopped for it: a.timer, b.service, d.service' up.out || { cat up.out; fail "status does not show the mode"; }
[ ! -e mode/system/b.service ] || fail "up did not stop the listed units"
mode "still here" > /dev/null 2>&1 || fail "a question while already up failed"
[ ! -e mode/system/b.service ] || fail "a conversation after up ended offline-AI mode"
FAKE_REFUSE="b.service" mode down > down.out 2>&1 && fail "down reported success although a unit did not restart"
grep -q 'could not restart b.service' down.out || { cat down.out; fail "a unit that did not restart was not reported"; }
[ -e mode/system/a.timer ] && [ -e mode/user/d.service ] || fail "down did not restart the units that could start"
jq -e '. == [[false, "b.service", "stop", null]]' run/offline-ai/evicted.json > /dev/null || fail "the unit that did not restart was not remembered"
mode down > /dev/null 2>&1 || fail "a second down did not restart the remembered unit"
[ -e mode/system/b.service ] && [ ! -e run/offline-ai/evicted.json ] || fail "the remembered unit was not restarted"

reset_units
MODE_MODEL=/nonexistent/model.gguf mode "anything" > nomodel.out 2>&1 && fail "a missing model did not fail"
[ -e mode/system/a.timer ] && [ -e mode/system/b.service ] && [ -e mode/user/d.service ] \
  || { cat nomodel.out; fail "units stopped for a model that could not load were not restarted"; }

# --- the model unit starts but never answers: the wait gives up, and
# what gave way comes back. The unit is still running and holding the
# reservation whose marker keeps those units from starting, so it must be
# stopped first; otherwise their `systemctl start` returns 0 having done
# nothing, and the record of them is wiped.
reset_units
FAKE_NEVER_HEALTHY=1 MODE_READY=2 mode up > notready.out 2>&1 && fail "a model that never became ready did not fail"
grep -q 'did not become ready' notready.out || { cat notready.out; fail "the wait did not report giving up"; }
[ ! -e mode/marker ] || fail "the marker outlived a failed load"
case "$(calls)" in
  *"user stop offline-ai-llm.service;"*"start d.service;"*) ;;
  *) fail "the model unit was not stopped before what gave way was restarted: $(calls)" ;;
esac
[ -e mode/system/b.service ] && [ -e mode/user/d.service ] || { cat notready.out; fail "units did not come back after a failed load"; }
[ ! -e run/offline-ai/evicted.json ] || fail "the record survived a failed load that restored everything"

# The reservation's stop failed inside the unit: the CLI stops it itself.
reset_units
mode up > /dev/null 2>&1 || fail "up before the sticky-marker case failed"
[ -e mode/marker ] || fail "up did not leave the marker"
FAKE_STICKY_MARKER=1 mode down > sticky1.out 2>&1 || { cat sticky1.out; fail "down failed when only the unit's own reservation stop had failed"; }
[ ! -e mode/marker ] || fail "down did not stop the reservation itself"
[ -e mode/user/d.service ] && [ -e mode/system/b.service ] || fail "gated units did not come back once the marker was cleared"
# The reservation will not stop at all: nothing gated is forgotten.
reset_units
mode up > /dev/null 2>&1 || fail "up before the stuck-marker case failed"
FAKE_STICKY_MARKER=2 mode down > sticky2.out 2>&1 && fail "down reported success while the marker kept units from starting"
grep -q 'did not start: its condition refused' sticky2.out || { cat sticky2.out; fail "a condition-refused start was taken for a restart"; }
grep -q 'still exists' sticky2.out || fail "the standing marker was not named"
[ ! -e mode/user/d.service ] || fail "the fake started a gated unit although the marker stood"
[ -e mode/system/a.timer ] || fail "the ungated timer did not come back"
jq -e 'map(.[1]) | sort == ["b.service", "d.service"]' run/offline-ai/evicted.json > /dev/null \
  || { cat run/offline-ai/evicted.json; fail "the gated units were forgotten"; }
rm -f mode/marker
mode down > /dev/null 2>&1 || fail "down after the marker was cleared did not restart the remembered units"
[ -e mode/user/d.service ] && [ -e mode/system/b.service ] && [ ! -e run/offline-ai/evicted.json ] || fail "remembered gated units were not restarted"

# The reservation did not start (the unit tolerates that): the model
# answers, and the operator is told the mode is unguarded.
reset_units
FAKE_NO_MARKER=1 mode up > nomarker.out 2>&1 || { cat nomarker.out; fail "up failed when only the reservation had failed"; }
grep -q 'no mode marker' nomarker.out || { cat nomarker.out; fail "a missing marker was not reported"; }
mode down > /dev/null 2>&1 || fail "down after the no-marker case failed"

# --- not enough memory once the listed units are stopped: other large
# units of the user are frozen, largest first, until the model fits, and
# thawed on the way out. Desktop applications and small units never are.
frozen() { cat "cg/user@1000.service/app.slice/$1/cgroup.freeze"; }
reset_units
truncate -s 2G model-00001-of-00001.gguf
echo "MemAvailable:   1048576 kB" > meminfo   # 1 GiB; the model needs 2 GiB plus 1 GiB headroom
MODE_MODEL="$PWD/model-00001-of-00001.gguf" mode up > freeze.out 2>&1 || { cat freeze.out; fail "up did not make room by freezing"; }
[ "$(frozen run-p1-i2.scope)" = 1 ] || { cat freeze.out; fail "the large agent job was not frozen"; }
[ "$(frozen mid.service)" = 0 ] || fail "more was frozen than the model needed"
[ "$(frozen app-chrome-1.scope)" = 0 ] || fail "a desktop application was frozen"
grep -q 'run-p1-i2.scope (frozen)' freeze.out || { cat freeze.out; fail "status does not show the frozen unit"; }
MODE_MODEL="$PWD/model-00001-of-00001.gguf" mode down > /dev/null 2>&1 || fail "down after freezing failed"
[ "$(frozen run-p1-i2.scope)" = 0 ] || fail "down did not thaw the frozen unit"
[ ! -e run/offline-ai/evicted.json ] || fail "the record survived a clean down after freezing"
[ "$(cat "cg/user@1000.service/session.slice/compositor.service/cgroup.freeze")" = 0 ] \
  || fail "a unit of the desktop session itself was frozen"

# A frozen unit whose processes ended meanwhile is gone: down still succeeds
# and forgets it, instead of failing on it for ever.
reset_units
echo "MemAvailable:   1048576 kB" > meminfo
MODE_MODEL="$PWD/model-00001-of-00001.gguf" mode up > /dev/null 2>&1 || fail "up before the vanished-unit case failed"
[ "$(frozen run-p1-i2.scope)" = 1 ] || fail "the vanished-unit case did not freeze"
mkdir -p mode/gone && touch mode/gone/run-p1-i2.scope
MODE_MODEL="$PWD/model-00001-of-00001.gguf" mode down > gone.out 2>&1 || { cat gone.out; fail "down failed on a unit that had gone"; }
[ ! -e run/offline-ai/evicted.json ] || fail "a unit that had gone stayed in the record"
rm -rf mode/gone; echo 0 > "cg/user@1000.service/app.slice/run-p1-i2.scope/cgroup.freeze"

reset_units
echo "MemAvailable:   0 kB" > meminfo   # even with everything frozen the model does not fit
truncate -s 8G model-00001-of-00001.gguf
MODE_MODEL="$PWD/model-00001-of-00001.gguf" mode up > short.out 2>&1 && fail "up succeeded without the memory for the model"
grep -q 'not enough memory' short.out || { cat short.out; fail "no message when memory stays short"; }
[ "$(frozen run-p1-i2.scope)" = 0 ] && [ "$(frozen mid.service)" = 0 ] \
  || { cat short.out; fail "units frozen for a model that could not load were not thawed"; }
[ -e mode/system/b.service ] || fail "units stopped for a model that could not load were not restarted"
if grep -q 'small.service' mode/calls; then fail "a unit too small to matter was frozen"; fi

# --- a transient model server holding GPU memory (pinned RAM on an APU,
# which freezing cannot free) is stopped and, on the way out, recreated
# from its recorded command line. A desktop application holding more GPU
# memory is left alone. One GPU client seen through two descriptors counts once.
cgroup app.slice/gpu-llm.service 200
gpu_proc() {  # gpu_proc <pid> <cgroup under the manager> <client id> <GiB>
  mkdir -p "proc/$1/fdinfo"
  echo "0::/user@1000.service/$2" > "proc/$1/cgroup"
  for fd in 3 4; do
    printf 'drm-pdev:\t0000:65:00.0\ndrm-client-id:\t%s\ndrm-total-gtt:\t1024 KiB\ndrm-resident-gtt:\t%s KiB\ndrm-resident-vram:\t0 KiB\n' \
      "$3" "$(($4 * 1048576))" > "proc/$1/fdinfo/$fd"
  done
}
gpu_proc 4242 app.slice/gpu-llm.service 7 6
gpu_proc 4343 app.slice/app-chrome-1.scope 8 8
mkdir -p mode/transient mode/gpu
touch mode/transient/gpu-llm.service
echo $((6 * 1048576)) > mode/gpu/gpu-llm.service
reset_units
touch mode/user/gpu-llm.service
truncate -s 4G model-00001-of-00001.gguf
echo "MemAvailable:   1048576 kB" > meminfo
MODE_MODEL="$PWD/model-00001-of-00001.gguf" mode up > gpu.out 2>&1 || { cat gpu.out; fail "up did not make room by stopping the GPU holder"; }
grep -q 'stopped gpu-llm.service (6.0 GiB of GPU memory)' gpu.out || { cat gpu.out; fail "the GPU holder was not stopped, or its memory was miscounted"; }
[ "$(frozen run-p1-i2.scope)" = 0 ] || fail "more gave way than the model needed"
if grep -q 'app-chrome' mode/calls; then fail "a desktop application was touched"; fi
MODE_MODEL="$PWD/model-00001-of-00001.gguf" mode down > /dev/null 2>&1 || fail "down after stopping the GPU holder failed"
[ "$(tr '\n' '|' < mode/relaunched)" = "--user|--unit=gpu-llm.service|--collect|--slice=app.slice|--working-directory=/srv|--setenv=A=1|--setenv=B=two words|--|/bin/llama|-m|a model.gguf|" ] \
  || fail "the transient unit was not recreated as it was: $(tr '\n' '|' < mode/relaunched 2>/dev/null)"

# --- what stopping and freezing cannot free, the kernel may move to swap:
# the model loads when idle anonymous memory that swap can take covers
# the rest, and says how much will move. A swap file frees RAM one for one.
swaps() { printf 'Filename\tType\tSize\tUsed\tPriority\n' > swaps; printf '%s\n' "$@" >> swaps; }
reset_units
touch mode/user/gpu-llm.service
printf 'MemAvailable:   0 kB\nAnonPages:      %s kB\n' $((20 * 1048576)) > meminfo
swaps "/var/lib/swapfile file $((30 * 1048576)) 0 -2"
truncate -s 30G model-00001-of-00001.gguf
MODE_MODEL="$PWD/model-00001-of-00001.gguf" mode up > swap.out 2>&1 || { cat swap.out; fail "up refused although swap could take the rest"; }
grep -q '20 GiB of other programs. idle memory will move to swap' swap.out || { cat swap.out; fail "no word on what moves to swap"; }
MODE_MODEL="$PWD/model-00001-of-00001.gguf" mode down > /dev/null 2>&1 || fail "down after a load that relied on swap failed"

# zram instead: it keeps the swapped pages in RAM, compressed, so at its
# current ratio of 2 the 20 GiB of idle memory frees only 10 GiB. Not
# enough for the 20 GiB still missing, and the refusal counts it that way.
reset_units
touch mode/user/gpu-llm.service
printf 'MemAvailable:   0 kB\nAnonPages:      %s kB\n' $((20 * 1048576)) > meminfo
swaps "/dev/zram0 partition $((40 * 1048576)) 0 5"
mkdir -p sysblock/zram0
echo "2000000 1000000 1100000 0 2000000 0 0 0 0" > sysblock/zram0/mm_stat
MODE_MODEL="$PWD/model-00001-of-00001.gguf" mode up > zram.out 2>&1 && fail "up loaded although zram frees only half of what moves into it"
grep -q '10 GiB more could go to swap' zram.out || { cat zram.out; fail "the refusal does not count zram at its compression ratio"; }
[ -e mode/system/b.service ] || fail "units stopped for a model zram could not make room for were not restarted"

# zram and the swap file together: zram (the higher priority) fills first.
# 16 GiB free in it at ratio 2 frees 8 GiB; the file frees the other 12
# one for one; so 28 GiB of the 40 GiB of idle memory moves to free 20.
reset_units
touch mode/user/gpu-llm.service
printf 'MemAvailable:   0 kB\nAnonPages:      %s kB\n' $((40 * 1048576)) > meminfo
swaps "/dev/zram0 partition $((32 * 1048576)) $((16 * 1048576)) 5" "/var/lib/swapfile file $((30 * 1048576)) 0 -2"
MODE_MODEL="$PWD/model-00001-of-00001.gguf" mode up > mixed.out 2>&1 || { cat mixed.out; fail "up refused although zram and the swap file together could take the rest"; }
grep -q '28 GiB of other programs. idle memory will move to swap' mixed.out || { cat mixed.out; fail "the message does not say how much really moves with zram in the mix"; }
MODE_MODEL="$PWD/model-00001-of-00001.gguf" mode down > /dev/null 2>&1 || fail "down after a load that relied on zram and the swap file failed"

# --- two models: the small one by default, the coder on demand. The
# table the module exports: the small model keeps today's unit,
# reservation and marker; the coder has its own, and a model in parts.
# Keys sorted, as builtins.toJSON writes them (so the coder comes first).
# Plenty of memory, so only the switching matters here.
echo "MemAvailable:   99999999 kB" > meminfo
truncate -s 1M small.gguf coder-00001-of-00002.gguf coder-00002-of-00002.gguf
jq -n -S --arg d "$PWD" '{
  small: {unit: "offline-ai-llm.service", model: ($d + "/small.gguf"),
          reservation: "memory-reserve-offline-ai.service", marker: ($d + "/mode/marker"),
          about: "small fixture, 1 MB, on the iGPU, 64k context: the one to use",
          fetch: "hf download small-fixture"},
  coder: {unit: "offline-ai-llm-coder.service", model: ($d + "/coder-00001-of-00002.gguf"),
          reservation: "memory-reserve-offline-ai-coder.service", marker: ($d + "/mode/marker-coder"),
          about: "coder fixture, 2 MB, CPU-only, 32k context: the fallback when the small one stumbles",
          fetch: "hf download coder-fixture"}}' > models.json
two() { OFFLINE_AI_MODELS="$(cat models.json)" OFFLINE_AI_DEFAULT_MODEL=small mode "$@"; }
active() { [ -e "mode/user/$1" ]; }

# Without OFFLINE_AI_DEFAULT_MODEL the default is the small model, not the
# name that happens to sort first in the table.
reset_units
OFFLINE_AI_MODELS="$(cat models.json)" mode models > two-default.out 2>&1 || { cat two-default.out; fail "models without OFFLINE_AI_DEFAULT_MODEL failed"; }
grep -q '^small: not loaded, on disk, default$' two-default.out \
  || { cat two-default.out; fail "without OFFLINE_AI_DEFAULT_MODEL the default is not the small model"; }

# A conversation loads the default model's unit; --model coder the coder's.
# From default mode either leaves nothing loaded and no marker behind.
reset_units
two "which model" > two-small.out 2>&1 || { cat two-small.out; fail "a default-model conversation failed"; }
case "$(calls)" in *"user start offline-ai-llm.service;"*) ;; *) fail "the default conversation did not load the small model: $(calls)" ;; esac
case "$(calls)" in *"start offline-ai-llm-coder.service"*) fail "the default conversation loaded the coder: $(calls)" ;; esac
reset_units
two --model coder "which model" > two-coder.out 2>&1 || { cat two-coder.out; fail "a --model coder conversation failed"; }
grep -q 'MODE ANSWER' two-coder.out || fail "no answer from the coder"
case "$(calls)" in *"user start offline-ai-llm-coder.service;"*) ;; *) fail "--model coder did not load the coder: $(calls)" ;; esac
case "$(calls)" in *"start offline-ai-llm.service"*) fail "--model coder loaded the small model: $(calls)" ;; esac
active offline-ai-llm-coder.service && fail "a --model coder conversation from default mode left the coder loaded"
[ ! -e mode/marker ] && [ ! -e mode/marker-coder ] || fail "a conversation from default mode left a marker"
[ -e mode/system/b.service ] && [ -e mode/user/d.service ] || fail "what gave way to the coder was not restarted"
[ ! -e run/offline-ai/evicted.json ] || fail "the record survived a coder conversation from default mode"

# While the mode is on, a conversation with the other model only switches
# models: the model it loaded stays, and so does the mode.
reset_units
two up > two-up.out 2>&1 || { cat two-up.out; fail "two-model up failed"; }
active offline-ai-llm.service && [ -e mode/marker ] || fail "up did not load the small model with its marker"
two --model coder "harder question" > two-switch-conv.out 2>&1 || { cat two-switch-conv.out; fail "a --model coder conversation with the small model loaded failed"; }
active offline-ai-llm-coder.service || fail "the coder did not stay loaded after a conversation started in the mode"
active offline-ai-llm.service && fail "the small model stayed active beside the coder"
[ ! -e mode/system/b.service ] || fail "a coder conversation started in the mode ended the mode"
two "easy question" > /dev/null 2>&1 || fail "a default-model conversation with the coder loaded failed"
active offline-ai-llm.service || fail "the small model did not stay loaded after switching back"
active offline-ai-llm-coder.service && fail "the coder stayed active beside the small model"

# Switching with `up`: the loaded model is stopped, its marker going with
# it, before the other starts; the switch is announced.
rm -f mode/calls
two --model coder up > two-switch.out 2>&1 || { cat two-switch.out; fail "--model coder up failed with the small model loaded"; }
grep -q 'switching from small to coder' two-switch.out || { cat two-switch.out; fail "the switch was not announced"; }
case "$(calls)" in
  *"user stop offline-ai-llm.service;"*"user start offline-ai-llm-coder.service;"*) ;;
  *) fail "the small model was not stopped before the coder started: $(calls)" ;;
esac
active offline-ai-llm.service && fail "the small model's unit stayed active after the switch"
active offline-ai-llm-coder.service || fail "the coder's unit is not active after the switch"
[ ! -e mode/marker ] || fail "the small model's marker outlived the switch"
[ -e mode/marker-coder ] || fail "the coder's marker is missing after the switch"
[ ! -e mode/system/b.service ] || fail "the switch ended offline-AI mode"

# status and models name the loaded model, and which is the default.
two status > two-status.out 2>&1 || { cat two-status.out; fail "status with the coder loaded failed"; }
grep -q '^model server: ready (coder)$' two-status.out || { cat two-status.out; fail "status does not name the loaded model"; }
grep -q '^models: small (not loaded, on disk, default); coder (loaded, on disk)$' two-status.out \
  || { cat two-status.out; fail "status does not list the models"; }
two models > two-models.out 2>&1 || { cat two-models.out; fail "models failed"; }
grep -q '^small: not loaded, on disk, default$' two-models.out || { cat two-models.out; fail "models does not describe the small model"; }
grep -q '^coder: loaded, on disk$' two-models.out || { cat two-models.out; fail "models does not describe the coder"; }

# down with the coder loaded stops it, clears every marker, restores.
rm -f mode/calls
two down > two-down.out 2>&1 || { cat two-down.out; fail "down with the coder loaded failed"; }
case "$(calls)" in *"user stop offline-ai-llm-coder.service;"*) ;; *) fail "down did not stop the coder: $(calls)" ;; esac
active offline-ai-llm-coder.service && fail "the coder stayed active after down"
[ ! -e mode/marker ] && [ ! -e mode/marker-coder ] || fail "a marker survived down"
[ -e mode/system/a.timer ] && [ -e mode/system/b.service ] && [ -e mode/user/d.service ] || fail "down did not restart what gave way to the coder"
[ ! -e run/offline-ai/evicted.json ] || fail "the record survived a clean down from the coder"
two status > two-status2.out 2>&1 || fail "status after down failed"
grep -q '^model server: inactive$' two-status2.out || { cat two-status2.out; fail "status after down does not say inactive"; }
grep -q '^models: small (not loaded, on disk, default); coder (not loaded, on disk)$' two-status2.out \
  || { cat two-status2.out; fail "status after down does not list both models unloaded"; }

# An unknown model exits 1 naming the models, before anything is touched;
# a model not on disk names its own fetch hint, and what gave way comes back.
reset_units
two --model nope "question" > two-nope.out 2>&1 && fail "an unknown --model did not fail"
[ "$(two --model nope "question" > /dev/null 2>&1; echo $?)" = 1 ] || fail "an unknown --model did not exit 1"
grep -q 'small' two-nope.out && grep -q 'coder' two-nope.out || { cat two-nope.out; fail "the unknown-model message does not name the models"; }
if grep -qs ' start ' mode/calls; then fail "an unknown --model started something: $(calls)"; fi
mv coder-00001-of-00002.gguf coder-away.gguf
two --model coder up > two-missing.out 2>&1 && fail "a coder that is not on disk did not fail"
grep -q 'coder-fixture' two-missing.out || { cat two-missing.out; fail "the missing coder does not name its fetch hint"; }
if grep -q 'small-fixture' two-missing.out; then fail "the missing coder named the small model's fetch hint"; fi
[ -e mode/system/b.service ] && [ -e mode/user/d.service ] || { cat two-missing.out; fail "units stopped for a coder that is not on disk were not restarted"; }
mv coder-away.gguf coder-00001-of-00002.gguf
two models > two-models2.out 2>&1 || fail "models after the missing-coder case failed"
grep -q '^coder: not loaded, on disk$' two-models2.out || { cat two-models2.out; fail "models does not see the coder back on disk"; }

# With the small model loaded, a switch to a coder that is not on disk
# fails before anything is stopped: the small model stays loaded with its
# marker, the mode stays on, and the message names the coder's fetch hint.
reset_units
two up > /dev/null 2>&1 || fail "up before the missing-coder switch failed"
mv coder-00001-of-00002.gguf coder-away.gguf
rm -f mode/calls
two --model coder "harder question" > two-missing-switch.out 2>&1 && fail "a switch to a coder that is not on disk did not fail"
grep -q 'coder-fixture' two-missing-switch.out || { cat two-missing-switch.out; fail "the missing-coder switch does not name the fetch hint"; }
if grep -qs 'stop offline-ai-llm.service' mode/calls; then fail "the small model was stopped for a coder that is not on disk: $(calls)"; fi
active offline-ai-llm.service && [ -e mode/marker ] || fail "the small model did not stay loaded when the coder was not on disk"
[ ! -e mode/system/b.service ] || fail "a failed switch ended offline-AI mode"
mv coder-away.gguf coder-00001-of-00002.gguf
two down > /dev/null 2>&1 || fail "down after the failed switch failed"

# --- the deployed units, read at eval time: each model unit names the
# other in Conflicts= and in After= (Conflicts= alone orders nothing, so
# a by-hand `systemctl --user start` of the other unit could run both
# servers at once; with the ordering, systemd.unit(5): stop jobs are
# ordered before start jobs), so systemd itself never holds both loaded;
# and the gated units (one user drop-in, one system unit) refuse to
# start while either model's marker stands.
small_conflicts=@small@
coder_conflicts=@coder@
case " $small_conflicts " in *" offline-ai-llm-coder.service "*) ;; *) fail "the small model's unit does not conflict with the coder's: '$small_conflicts'" ;; esac
case " $coder_conflicts " in *" offline-ai-llm.service "*) ;; *) fail "the coder's unit does not conflict with the small model's: '$coder_conflicts'" ;; esac
small_after=@small_or@
coder_after=@coder_or@
case " $small_after " in *" offline-ai-llm-coder.service "*) ;; *) fail "the small model's unit is not ordered after the coder's (After=): '$small_after'" ;; esac
case " $coder_after " in *" offline-ai-llm.service "*) ;; *) fail "the coder's unit is not ordered after the small model's (After=): '$coder_after'" ;; esac
gated_user=@gatedUserDropIn@
gated_system=@gatedSystemConditions@
for marker in /run/memory-reserve/offline-ai /run/memory-reserve/offline-ai-coder; do
  printf '%s\n' "$gated_user" | grep -qx "ConditionPathExists=!$marker" \
    || fail "the gated user drop-in lacks ConditionPathExists=!$marker: $gated_user"
  case " $gated_system " in *" !$marker "*) ;; *) fail "the gated system units lack !$marker: '$gated_system'" ;; esac
done

# --- the help text is a complete reference (see helpUnit), reached by
# both `help` and --help, and carries the table's lines and fetch hints.
OFFLINE_AI_MODELS="$(cat models.json)" OFFLINE_AI_DEFAULT_MODEL=small python3 @helpUnit@ "$script" \
  || fail "the help text is not a complete reference"
two --help > two-help.out 2>&1 || { cat two-help.out; fail "--help failed"; }
two help > two-help2.out 2>&1 || fail "help failed"
cmp -s two-help.out two-help2.out || fail "help and --help print different texts"
grep -q 'coder-fixture' two-help.out && grep -q 'the fallback when the small one stumbles' two-help.out \
  || { cat two-help.out; fail "--help does not carry the coder's line and fetch hint"; }

python3 @swapUnit@ "$script" || fail "swap accounting is wrong"

mkdir -p "$out"
echo 'offline-ai harness passed' > "$out/result"
