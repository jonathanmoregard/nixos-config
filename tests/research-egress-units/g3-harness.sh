# G3 (research-mcp-protocheck, the package the host installs) against a
# private scraper state tree: broker-only must not be entered while the
# scraper microVM still runs older code than the host is switched to.
#
# The copy run here differs from the installed script in two strings only:
# the user it insists on (the build user here, jonathan on the host) and
# /var/lib/microvms (moved under the workspace). No MCP process runs in the
# build, and the log covers the window with no legacy dial, so check 3 is
# the only one that can fail.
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

NEW=/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-research-agent-src
OLD=/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-research-agent-src

# g3 <name> <booted source>|none [<current source>]: run G3 with the scraper's
# booted and current runners naming those sources; sets RC, output in $G/out.
g3() {
  G=$PWD/g3/$1
  local st=$G/microvms/scraper
  mkdir -p "$st" "$G/run" "$G/booted" "$G/current"
  for r in booted current; do
    local v
    if [ "$r" = booted ]; then v=$2; else v=${3:-$NEW/scraper}; fi
    if [ "$v" != none ]; then
      mkdir -p "$G/$r/share/microvm/virtiofs/workspace"
      printf '%s\n' "$v" > "$G/$r/share/microvm/virtiofs/workspace/source"
    fi
    ln -s "$G/$r" "$st/$r"
  done
  [ "$(grep -c '"jonathan"' "$bin")" = 1 ] || fail "G3's user check changed shape"
  [ "$(grep -c '/var/lib/microvms/scraper/' "$bin")" = 1 ] || fail "G3's scraper state path changed shape"
  sed -e "s|\"jonathan\"|\"$(id -un)\"|" -e "s|/var/lib/microvms/|$G/microvms/|" "$bin" > "$G/g3.py"
  printf '2000-01-01T00:00:00.000 lane: older than the window\n' > "$G/server.log"
  XDG_RUNTIME_DIR=$G/run RESEARCH_AGENT_LOG=$G/server.log "$py" "$G/g3.py" --window-hours 1 > "$G/out" 2>&1
  RC=$?
}

# Rolled: booted and current mount the same source.
g3 rolled "$NEW/scraper"
[ "$RC" = 0 ] && grep -qx "G3 PASS" "$G/out" || fail "g3-rolled: rc=$RC, want a pass"
grep -qx "ok   scraper runs current code $NEW" "$G/out" || fail "g3-rolled: no scraper ok line"
echo "g3-rolled: PASS: ok"

# Not rolled: booted is the older code.
g3 unrolled "$OLD/scraper"
[ "$RC" = 1 ] && grep -qx "G3 FAIL" "$G/out" || fail "g3-unrolled: rc=$RC, want a refusal"
grep -qF "FAIL scraper: booted code $OLD != current $NEW" "$G/out" || fail "g3-unrolled: refusal does not name the scraper's code"
echo "g3-unrolled: FAIL on the un-rolled scraper: ok"

# Booted runner names no source: not proven, refused.
g3 unreadable none
[ "$RC" = 1 ] || fail "g3-unreadable: rc=$RC, want a refusal"
grep -qF "FAIL scraper: cannot prove it runs current code" "$G/out" || fail "g3-unreadable: no refusal reason"
echo "g3-unreadable: FAIL: ok"
