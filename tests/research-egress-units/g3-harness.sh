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
# Inputs (env): protocheck (the package).
set -uo pipefail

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
OLDLINE='2000-01-01T00:00:00.000 INFO pid=1 research-agent lane: older than the window'
legacy_line() {
  printf '%s.000 INFO pid=2 research-agent egress dial id=r%s mode=legacy reason=guest-pre-broker era=legacy-ok\n' \
    "$(date -d '-10 min' +%Y-%m-%dT%H:%M:%S)" "$1"
}

# g3 <name>: run G3 against $G=$PWD/g3/<name>; sets RC, output in $G/out.
# Knobs (env, reset after each run):
#   SB / SC   the scraper's booted / current workspace source ($NEW/scraper)
#   RB / RCUR the research VM's booted / current workspace source ($NEW)
#             (`none`: that runner names no source)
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
    for r in booted current; do
      case $vm/$r in
        scraper/booted) v=${SB:-$NEW/scraper} ;;
        scraper/current) v=${SC:-$NEW/scraper} ;;
        research-agent/booted) v=${RB:-$NEW} ;;
        research-agent/current) v=${RCUR:-$NEW} ;;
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
  env "${envs[@]}" XDG_RUNTIME_DIR="$G/run" "$py" "$G/g3.py" --window-hours 1 > "$G/out" 2>&1
  RC=$?
  [ -z "${CHMOD:-}" ] || chmod 644 "$G/$CHMOD"
  unset SB SC RB RCUR LOGMODE SETUP CHMOD
}

# Rolled: both VMs' booted and current mount the same source; the log
# reaches back over the window with no legacy dial. Every check says ok.
g3 rolled
[ "$RC" = 0 ] && grep -qx "G3 PASS" "$G/out" || fail "g3-rolled: rc=$RC, want a pass"
grep -qx "ok   scraper runs current code $NEW" "$G/out" || fail "g3-rolled: no scraper ok line"
grep -qx "ok   research VM runs current code $NEW" "$G/out" || fail "g3-rolled: no research VM ok line"
grep -q "^ok   server.log: no mode=legacy dial in the 1 h window since .* ($G/server.log and its rotations reach back to 2000-01-01T00:00:00)$" "$G/out" \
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
