# G3 (research-mcp-protocheck, the package the host installs) against a
# private microvm state tree and a private server.log: broker-only must not
# be entered while either microVM still runs older code than the host is
# switched to, or while server.log (or a logrotate rotation of it) holds a
# legacy dial inside the window.
#
# The copy run here differs from the installed script in two strings only:
# the user it insists on (the build user here, jonathan on the host) and
# /var/lib/microvms (moved under the workspace). No MCP process runs in the
# build, so the marker check passes over nothing; every case sets the rest.
#
# Inputs (env): protocheck (the package); moveLink and fakeMcp (this
# directory's g3-move-link.py and fake-research-agent-mcp-bootstrap.py).
set -uo pipefail
moveLink=${moveLink:-$(dirname "$0")/g3-move-link.py}
fakeMcp=${fakeMcp:-$(dirname "$0")/fake-research-agent-mcp-bootstrap.py}

fail() {
  echo "FAIL: $*"
  [ -f "${G:-/nonexistent}/out" ] && { echo "=== G3 output ==="; cat "$G/out"; }
  exit 1
}

bin=$protocheck/bin/research-mcp-protocheck
[ -f "$bin" ] || fail "no $bin"
py=$(head -n 1 "$bin" | sed -n 's/^#! *//p')
[ -x "$py" ] || fail "G3's interpreter line is not an executable path: $(head -n 1 "$bin")"
[ "$(grep -c '"jonathan"' "$bin")" = 1 ] || fail "G3's user check changed shape"
[ "$(grep -c '/var/lib/microvms/' "$bin")" = 1 ] || fail "G3's microvm state path changed shape"

NEW=/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-research-agent-src
OLD=/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-research-agent-src
# research-agent (195477c on) stamps server.log in UTC, with the Z.
OLDLINE='2000-01-01T00:00:00.000Z INFO pid=1 research-agent lane: older than the window'
legacy_line() {
  printf '%s.000Z INFO pid=2 research-agent egress dial id=r%s mode=legacy reason=guest-pre-broker era=legacy-ok\n' \
    "$(date -u -d '-10 min' +%Y-%m-%dT%H:%M:%S)" "$1"
}

# g3 <name>: run G3 against $G=$PWD/g3/<name>; sets RC, output in $G/out.
# Knobs (env, reset after each run):
#   SB / SC / SN    the scraper's booted / current / next workspace source
#                   ($NEW/scraper; SN defaults to SC)
#   RB / RCUR / RN  the research VM's ($NEW; RN defaults to RCUR)
#                   (`none`: that runner names no source)
#   WIN       --window-hours (1)
#   G3_NOW    pin time.time() (epoch seconds) for G3
#   G3_PRE    python run in G3's interpreter before it (test hooks)
#   TZ_G3     TZ for G3 (default: the build's)
#   LOGMODE   env:  RESEARCH_AGENT_LOG=$G/server.log (default)
#             xdg:  no RESEARCH_AGENT_LOG, XDG_STATE_HOME=$G/state
#             home: no RESEARCH_AGENT_LOG, XDG_STATE_HOME empty, HOME=$G/home
#   SETUP     a function run with $G and $LOG set, before G3, to write the
#             log; default: one line older than the window in $LOG
g3() {
  G=$PWD/g3/$1
  mkdir -p "$G/run"
  local vm r v
  for vm in scraper research-agent; do
    mkdir -p "$G/microvms/$vm"
    for r in booted current next; do
      case $vm/$r in
        scraper/booted) v=${SB:-$NEW/scraper} ;;
        scraper/current) v=${SC:-$NEW/scraper} ;;
        scraper/next) v=${SN:-${SC:-$NEW/scraper}} ;;
        research-agent/booted) v=${RB:-$NEW} ;;
        research-agent/current) v=${RCUR:-$NEW} ;;
        research-agent/next) v=${RN:-${RCUR:-$NEW}} ;;
      esac
      mkdir -p "$G/$vm-$r"
      if [ "$v" != none ]; then
        mkdir -p "$G/$vm-$r/share/microvm/virtiofs/workspace"
        printf '%s\n' "$v" > "$G/$vm-$r/share/microvm/virtiofs/workspace/source"
      fi
      ln -s "$G/$vm-$r" "$G/microvms/$vm/$r"
    done
  done
  sed -e "s|\"jonathan\"|\"$(id -un)\"|" -e "s|/var/lib/microvms/|$G/microvms/|" "$bin" > "$G/g3.py"
  local -a envs
  case ${LOGMODE:-env} in
    env) LOG=$G/server.log; envs=(RESEARCH_AGENT_LOG="$LOG" XDG_STATE_HOME="$G/wrong" HOME="$G/wrong") ;;
    xdg) LOG=$G/state/research-agent/server.log; envs=(-u RESEARCH_AGENT_LOG XDG_STATE_HOME="$G/state" HOME="$G/wrong") ;;
    home) LOG=$G/home/.local/state/research-agent/server.log; envs=(-u RESEARCH_AGENT_LOG XDG_STATE_HOME= HOME="$G/home") ;;
  esac
  mkdir -p "$(dirname "$LOG")"
  if [ -n "${SETUP:-}" ]; then "$SETUP"; else printf '%s\n' "$OLDLINE" > "$LOG"; fi
  [ -z "${CHMOD:-}" ] || chmod 000 "$G/$CHMOD"
  [ -z "${TZ_G3:-}" ] || envs+=(TZ="$TZ_G3")
  # G3 itself, through a shim that may pin its clock and run a hook first.
  env "${envs[@]}" XDG_RUNTIME_DIR="$G/run" G3_NOW="${G3_NOW:-}" G3_PRE="${G3_PRE:-}" "$py" -c '
import os, runpy, sys, time
if os.environ["G3_NOW"]:
    now = float(os.environ["G3_NOW"])
    time.time = lambda: now
exec(os.environ["G3_PRE"])
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")' "$G/g3.py" --window-hours "${WIN:-1}" > "$G/out" 2>&1
  RC=$?
  [ -z "${CHMOD:-}" ] || chmod 644 "$G/$CHMOD"
  unset SB SC SN RB RCUR RN LOGMODE SETUP CHMOD WIN G3_NOW G3_PRE TZ_G3
}

# Rolled: both VMs' booted and current mount the same source; the log
# reaches back over the window with no legacy dial. Every check says ok.
g3 rolled
[ "$RC" = 0 ] && grep -qx "G3 PASS" "$G/out" || fail "g3-rolled: rc=$RC, want a pass"
grep -qx "ok   scraper runs current code $NEW" "$G/out" || fail "g3-rolled: no scraper ok line"
grep -qx "ok   research VM runs current code $NEW" "$G/out" || fail "g3-rolled: no research VM ok line"
grep -q "^ok   server.log: no mode=legacy dial in the 1 h window since .* ($G/server.log and its rotations reach back to 2000-01-01T00:00:00Z)$" "$G/out" \
  || fail "g3-rolled: no server.log ok line"
echo "g3-rolled: PASS, ok for scraper, research VM and server.log: ok"

# Not rolled: the scraper's booted is the older code.
SB=$OLD/scraper g3 unrolled
[ "$RC" = 1 ] && grep -qx "G3 FAIL" "$G/out" || fail "g3-unrolled: rc=$RC, want a refusal"
grep -qF "FAIL scraper: booted code $OLD != current $NEW" "$G/out" || fail "g3-unrolled: refusal does not name the scraper's code"
echo "g3-unrolled: FAIL on the un-rolled scraper: ok"

# The scraper's booted runner names no source: not proven, refused.
SB=none g3 unreadable
[ "$RC" = 1 ] || fail "g3-unreadable: rc=$RC, want a refusal"
grep -qF "FAIL scraper: cannot prove it runs current code" "$G/out" || fail "g3-unreadable: no refusal reason"
echo "g3-unreadable: FAIL: ok"

# Check 4: the research VM's guest code is its /workspace share source (it
# carries scripts/.guest-protocol, what the MCP's guest probe reads). Booted
# older than current = a guest still pre-broker: broker-only would fail
# every call closed. The scraper has rolled, so check 4 alone refuses.
RB=$OLD g3 ra-unrolled
[ "$RC" = 1 ] && grep -qx "G3 FAIL" "$G/out" || fail "g3-ra-unrolled: rc=$RC, want a refusal"
grep -qF "FAIL research VM: booted code $OLD != current $NEW" "$G/out" || fail "g3-ra-unrolled: refusal does not name the research VM's code"
grep -qx "ok   scraper runs current code $NEW" "$G/out" || fail "g3-ra-unrolled: the scraper check should pass"
[ "$(grep -c '^FAIL ' "$G/out")" = 1 ] || fail "g3-ra-unrolled: refused for more than the research VM"
echo "g3-ra-unrolled: FAIL on the un-rolled research VM alone: ok"

# Its booted runner names no source (a VM never started): refused.
RB=none g3 ra-missing
[ "$RC" = 1 ] || fail "g3-ra-missing: rc=$RC, want a refusal"
grep -qF "FAIL research VM: cannot prove it runs current code: $G/microvms/research-agent/booted/share/microvm/virtiofs/workspace/source unreadable" "$G/out" \
  || fail "g3-ra-missing: no refusal reason"
echo "g3-ra-missing: FAIL: ok"

# Its current runner's source file unreadable: refused, not skipped.
CHMOD=research-agent-current/share/microvm/virtiofs/workspace/source g3 ra-unreadable
[ "$RC" = 1 ] || fail "g3-ra-unreadable: rc=$RC, want a refusal"
grep -qF "FAIL research VM: cannot prove it runs current code: $G/microvms/research-agent/current/share/microvm/virtiofs/workspace/source unreadable (PermissionError)" "$G/out" \
  || fail "g3-ra-unreadable: no refusal reason"
echo "g3-ra-unreadable: FAIL: ok"

# Names something outside the store: refused.
RCUR=garbage g3 ra-nostore
[ "$RC" = 1 ] || fail "g3-ra-nostore: rc=$RC, want a refusal"
grep -qF "FAIL research VM: cannot prove it runs current code: $G/microvms/research-agent/current/share/microvm/virtiofs/workspace/source names no store path" "$G/out" \
  || fail "g3-ra-nostore: no refusal reason"
echo "g3-ra-nostore: FAIL: ok"

# logrotate (rotate 9, no dateext, no compression) moves a legacy dial into
# server.log.1 .. .9 while writers reopen a fresh server.log: G3 still
# sees it, at both ends of that range.
rot1() { printf '%s\n' "$OLDLINE" > "$LOG.1"; legacy_line 1 >> "$LOG.1"; legacy_line 0 | sed 's/mode=legacy reason=guest-pre-broker/mode=broker reason=broker-present/' > "$LOG"; }
SETUP=rot1 g3 legacy-in-1
[ "$RC" = 1 ] || fail "g3-legacy-in-1: rc=$RC, want a refusal"
grep -qF "FAIL mode=legacy dial inside the window: $G/server.log.1: " "$G/out" || fail "g3-legacy-in-1: the rotated legacy dial was not seen"
[ "$(grep -c '^FAIL ' "$G/out")" = 1 ] || fail "g3-legacy-in-1: refused for more than the rotated dial"
echo "g3-legacy-in-1: FAIL on a legacy dial only in server.log.1: ok"

rot9() { printf '%s\n' "$OLDLINE" > "$LOG.9"; legacy_line 9 >> "$LOG.9"; : > "$LOG"; }
SETUP=rot9 g3 legacy-in-9
[ "$RC" = 1 ] || fail "g3-legacy-in-9: rc=$RC, want a refusal"
grep -qF "FAIL mode=legacy dial inside the window: $G/server.log.9: " "$G/out" || fail "g3-legacy-in-9: the oldest rotation was not read"
echo "g3-legacy-in-9: FAIL on a legacy dial only in server.log.9: ok"

# Default path, as research-agent's server.py resolves it (no
# RESEARCH_AGENT_LOG): $XDG_STATE_HOME/research-agent/server.log, else
# ~/.local/state/research-agent/server.log (an empty XDG_STATE_HOME counts
# as unset). A legacy dial there must be seen, and named by that path.
withlegacy() { printf '%s\n' "$OLDLINE" > "$LOG"; legacy_line 2 >> "$LOG"; }
LOGMODE=xdg SETUP=withlegacy g3 default-xdg
[ "$RC" = 1 ] || fail "g3-default-xdg: rc=$RC, want a refusal"
grep -qF "FAIL mode=legacy dial inside the window: $G/state/research-agent/server.log: " "$G/out" \
  || fail "g3-default-xdg: G3 did not read \$XDG_STATE_HOME/research-agent/server.log"
echo "g3-default-xdg: reads \$XDG_STATE_HOME/research-agent/server.log: ok"

LOGMODE=home SETUP=withlegacy g3 default-home
[ "$RC" = 1 ] || fail "g3-default-home: rc=$RC, want a refusal"
grep -qF "FAIL mode=legacy dial inside the window: $G/home/.local/state/research-agent/server.log: " "$G/out" \
  || fail "g3-default-home: G3 did not read ~/.local/state/research-agent/server.log"
echo "g3-default-home: reads ~/.local/state/research-agent/server.log: ok"

LOGMODE=home g3 default-home-clean
[ "$RC" = 0 ] || fail "g3-default-home-clean: rc=$RC, want a pass"
grep -qF "($G/home/.local/state/research-agent/server.log and its rotations reach back to" "$G/out" \
  || fail "g3-default-home-clean: the ok line does not name the default log"
echo "g3-default-home-clean: PASS on the default log: ok"

# ---- Three links (#444 tVbH): `next` is what the switch staged, `current`
# what the roll approved. G3 passes only once both VMs run their `next`:
# booted == current == next.
C3=/nix/store/cccccccccccccccccccccccccccccccc-research-agent-src
RN=$C3 g3 ra-next-ahead
[ "$RC" = 1 ] || fail "g3-ra-next-ahead: rc=$RC: a staged runner the roll has not approved must refuse"
grep -qF "FAIL research VM: current code $NEW != next $C3" "$G/out" \
  || fail "g3-ra-next-ahead: refusal does not name current and next"
echo "g3-ra-next-ahead: FAIL on booted == current != next: ok"

SN=$C3/scraper g3 scraper-next-ahead
[ "$RC" = 1 ] || fail "g3-scraper-next-ahead: rc=$RC, want a refusal"
grep -qF "FAIL scraper: current code $NEW != next $C3" "$G/out" \
  || fail "g3-scraper-next-ahead: refusal does not name current and next"
echo "g3-scraper-next-ahead: FAIL: ok"

# ---- One snapshot (#444 AEVvJ): G3 reads every VM's links once and
# re-reads them at its end. Here a switch plus an out-of-roll start move the
# research VM's booted, current and next to N2 right after G3's second
# source read: at no instant did both VMs run what was staged.
N2=/nix/store/22222222222222222222222222222222-research-agent-src
G3_PRE="
import builtins, os
_open, _n = builtins.open, [0]
def _hook(p, *a, **k):
    f = _open(p, *a, **k)
    if str(p).endswith('/workspace/source'):
        _n[0] += 1
        if _n[0] == 2:
            g = os.environ['XDG_RUNTIME_DIR'][:-len('/run')]
            for r in ('booted', 'current', 'next'):
                d = g + '/n2-' + r + '/share/microvm/virtiofs/workspace'
                os.makedirs(d, exist_ok=True)
                with _open(d + '/source', 'w') as w:
                    w.write('$N2' + chr(10))
                os.symlink(g + '/n2-' + r, g + '/microvms/research-agent/.' + r)
                os.rename(g + '/microvms/research-agent/.' + r, g + '/microvms/research-agent/' + r)
    return f
builtins.open = _hook
" g3 toctou
[ -d "$G/n2-booted" ] || fail "g3-toctou: precondition: the hook never ran"
[ "$RC" = 1 ] || fail "g3-toctou: rc=$RC: links that moved during the check must refuse"
grep -qF "FAIL runner links changed during the check: research-agent/booted" "$G/out" \
  || fail "g3-toctou: refusal does not name the moved link"
echo "g3-toctou: FAIL on links moved mid-check: ok"

# ---- Aware timestamps (#444 vxOr): server.log is stamped in UTC with the
# Z; G3 compares instants, never local wall-clock strings, so on a host
# whose clock repeats an hour (Europe/Stockholm, 2026-10-25 03:00 CEST ->
# 02:00 CET; a POSIX TZ, no tzdata needed) it neither drops a dial nor
# claims coverage.
STHLM='CET-1CEST,M3.5.0,M10.5.0/3'
utc() { date -u -d "$1" +%s; }
# A: now 2026-10-26 00:30Z, cutoff 2026-10-25 00:30Z (02:30 CEST). The dial
# at 01:15Z is 02:15 CET, 45 min inside the window.
dstA() {
  printf '%s\n' '2026-10-24T10:00:00.000Z INFO pid=4 research-agent egress dial id=b1 mode=broker reason=broker-present era=legacy-ok' \
    '2026-10-25T01:15:00.000Z INFO pid=4 research-agent egress dial id=l1 mode=legacy reason=broker-unavailable era=legacy-ok' >> "$LOG"
}
TZ_G3=$STHLM WIN=24 G3_NOW=$(utc '2026-10-26 00:30') SETUP=dstA g3 dst-dial
[ "$RC" = 1 ] || fail "g3-dst-dial: rc=$RC, want a refusal"
grep -qF "FAIL mode=legacy dial inside the window: $G/server.log: 2026-10-25T01:15:00.000Z " "$G/out" \
  || fail "g3-dst-dial: the dial in the repeated hour was not seen"
[ "$(grep -c '^FAIL ' "$G/out")" = 1 ] || fail "g3-dst-dial: refused for more than the dial"
echo "g3-dst-dial: FAIL on a dial in the repeated hour: ok"

# B: cutoff 00:10Z; the oldest retained line is 01:05Z, after it.
dstB() {
  printf '%s\n' '2026-10-25T01:05:00.000Z INFO pid=4 research-agent egress dial id=b1 mode=broker reason=broker-present era=legacy-ok' >> "$LOG.9"
  printf '%s\n' '2026-10-25T12:00:00.000Z INFO pid=4 research-agent egress dial id=b2 mode=broker reason=broker-present era=legacy-ok' >> "$LOG"
}
TZ_G3=$STHLM WIN=24 G3_NOW=$(utc '2026-10-26 00:10') SETUP=dstB g3 dst-coverage
[ "$RC" = 1 ] || fail "g3-dst-coverage: rc=$RC, want a refusal"
grep -qF "FAIL $G/server.log: covers only since 2026-10-25T01:05:00Z, not the whole 24 h window (since 2026-10-25T00:10:00Z)" "$G/out" \
  || fail "g3-dst-coverage: coverage not judged in UTC"
echo "g3-dst-coverage: FAIL, the log starts inside the window: ok"

# C: the same instants, the legacy dial before the cutoff: a pass, the
# window and the reach both named in UTC.
dstC() {
  printf '%s\n' '2026-10-24T10:00:00.000Z INFO pid=4 research-agent egress dial id=l0 mode=legacy reason=broker-unavailable era=legacy-ok' \
    '2026-10-25T01:15:00.000Z INFO pid=4 research-agent egress dial id=b1 mode=broker reason=broker-present era=legacy-ok' >> "$LOG"
}
TZ_G3=$STHLM WIN=24 G3_NOW=$(utc '2026-10-26 00:30') SETUP=dstC g3 dst-pass
[ "$RC" = 0 ] || fail "g3-dst-pass: rc=$RC, want a pass"
grep -qF "ok   server.log: no mode=legacy dial in the 24 h window since 2026-10-25T00:30:00Z ($G/server.log and its rotations reach back to 2026-10-24T10:00:00Z)" "$G/out" \
  || fail "g3-dst-pass: no UTC ok line"
echo "g3-dst-pass: PASS with the dial before the cutoff: ok"

# A stamped line without an offset (#444 AEVvE): its instant is unknown, so
# it can neither prove coverage nor be cleared of a dial. Fail closed.
naive() { printf '%s\n' '2000-01-01T00:00:00.000 INFO pid=1 research-agent egress dial id=b0 mode=broker reason=broker-present era=legacy-ok' >> "$LOG"; }
SETUP=naive g3 naive-stamp
[ "$RC" = 1 ] || fail "g3-naive-stamp: rc=$RC: a line stamped without an offset must refuse"
grep -qF "FAIL $G/server.log: 1 line(s) stamped without a UTC offset" "$G/out" \
  || fail "g3-naive-stamp: refusal does not name the offset-less line"
echo "g3-naive-stamp: FAIL closed: ok"

# ---- The end re-read covers every link (#444 AF1RM, AF1RN): one link
# moves right after G3's snapshot, to a twin runner naming the same source
# (g3-move-link.py). Each VM still reads as rolled through the snapshot's
# runners, so only the end re-read can refuse. All six links, one at a
# time: a re-read of fewer (one VM's links, `booted` only) passes one.
for vm in scraper research-agent; do
  for r in booted current next; do
    G3_PRE="import runpy; runpy.run_path('$moveLink', init_globals={'VM': '$vm', 'LINK': '$r'})" g3 "moved-$vm-$r"
    [ -d "$G/$vm-$r-twin" ] || fail "g3-moved-$vm-$r: precondition: the hook never ran"
    [ "$RC" = 1 ] || fail "g3-moved-$vm-$r: rc=$RC: $vm/$r moved after the snapshot and G3 did not refuse"
    grep -qF "FAIL runner links changed during the check: $vm/$r $G/$vm-$r -> $G/$vm-$r-twin (" "$G/out" \
      || fail "g3-moved-$vm-$r: refusal does not name the moved link"
    [ "$(grep -c '^FAIL ' "$G/out")" = 1 ] || fail "g3-moved-$vm-$r: refused for more than the moved link"
  done
done
echo "g3-moved: FAIL on each of the six links moved after the snapshot: ok"

# ---- The research VM runs the scraper's code (#444 AF1Q7): each VM's
# booted, current and next agree, but not with the other VM's (the roll's
# order, research after the scraper, not done yet). broker-only needs both
# on the one source, either way round.
RB=$OLD RCUR=$OLD g3 split
[ "$RC" = 1 ] || fail "g3-split: rc=$RC: the scraper on NEW, the research VM on OLD must refuse"
grep -qF "FAIL research VM code $OLD != the scraper's $NEW " "$G/out" || fail "g3-split: refusal does not name both VMs' code"
[ "$(grep -c '^FAIL ' "$G/out")" = 1 ] || fail "g3-split: refused for more than the split"
SB=$OLD/scraper SC=$OLD/scraper g3 split-rev
[ "$RC" = 1 ] || fail "g3-split-rev: rc=$RC: the research VM on NEW, the scraper on OLD must refuse"
grep -qF "FAIL research VM code $NEW != the scraper's $OLD " "$G/out" || fail "g3-split-rev: refusal does not name both VMs' code"
echo "g3-split: FAIL with the two VMs on different code, either way round: ok"

# ---- Every live MCP process logs where check 2 reads (#444 review body:
# an authoritative log for every MCP session). A session's server writes
# the log research-agent-mcp's wrapper labels on its python command line
# (`-X research_agent_log=<path>`; its environ is unreadable, the bootstrap
# making it non-dumpable). One live, marked MCP process, its log elsewhere
# holding a legacy dial from 10 min ago: G3 must refuse rather than pass on
# the log it reads. With the label naming G3's log it passes; with no label
# (not started by the wrapper) it refuses.
# fake_mcp [python options]: a live MCP process (FAKE) started as the
# wrapper starts the bootstrap, marked with its own start tick as
# research-agent's mcp_marker.py does.
fake_mcp() {
  "$py" "$@" "$fakeMcp" &
  FAKE=$!
  for _ in $(seq 100); do grep -qa research-agent-mcp-bootstrap "/proc/$FAKE/cmdline" 2>/dev/null && break; sleep 0.05; done
  local st rest
  st=$(cat "/proc/$FAKE/stat"); rest=${st##*)}
  # Field 22 (start tick) is the 20th after the comm's closing paren.
  # shellcheck disable=SC2086
  set -- $rest
  mkdir -p "$G/run/research-agent-mcp"
  printf '%s\n' "${20}" > "$G/run/research-agent-mcp/$FAKE"
}
mcp_elsewhere() { printf '%s\n' "$OLDLINE" > "$LOG"; legacy_line alt > "$G/alt.log"; fake_mcp -X "research_agent_log=$G/alt.log"; }
mcp_here() { printf '%s\n' "$OLDLINE" > "$LOG"; fake_mcp -X "research_agent_log=$LOG"; }
mcp_unlabelled() { printf '%s\n' "$OLDLINE" > "$LOG"; fake_mcp; }
SETUP=mcp_elsewhere g3 mcp-log-elsewhere
kill "$FAKE"; wait "$FAKE" 2>/dev/null
grep -qx "examined 1 MCP process(es) of uid $(id -u)" "$G/out" || fail "g3-mcp-log-elsewhere: precondition: G3 did not examine the one MCP process"
[ "$RC" = 1 ] || fail "g3-mcp-log-elsewhere: rc=$RC: a live MCP logging a legacy dial elsewhere passed"
grep -qF "FAIL pid $FAKE: logs to $G/alt.log, not $G/server.log" "$G/out" || fail "g3-mcp-log-elsewhere: refusal does not name the process's log"
SETUP=mcp_here g3 mcp-log-here
kill "$FAKE"; wait "$FAKE" 2>/dev/null
[ "$RC" = 0 ] || fail "g3-mcp-log-here: rc=$RC: a marked MCP logging where G3 reads must pass"
grep -qx "ok   pid $FAKE: protocol marker present" "$G/out" || fail "g3-mcp-log-here: the process is not reported ok"
SETUP=mcp_unlabelled g3 mcp-log-unlabelled
kill "$FAKE"; wait "$FAKE" 2>/dev/null
[ "$RC" = 1 ] || fail "g3-mcp-log-unlabelled: rc=$RC: an MCP whose log is unknown passed"
grep -qF "FAIL pid $FAKE: no log label" "$G/out" || fail "g3-mcp-log-unlabelled: refusal does not say why"
echo "g3-mcp-log: FAIL on a live MCP logging elsewhere or unlabelled, PASS on one logging here: ok"
