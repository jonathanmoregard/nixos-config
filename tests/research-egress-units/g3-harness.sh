# G3 (research-mcp-protocheck, the package the host installs) against a
# stubbed guest (ssh on PATH), a fake broker admin socket and a private
# microvm state tree: broker-only must not be entered while a live MCP
# process is pre-pull, the research VM's guest does not answer broker-v1,
# the broker does not read the scraper as broker-capable, or a roll is
# pending.
#
# The copy run here differs from the installed script in two strings only:
# the user it insists on (the build user here, jonathan on the host) and
# /var/lib/microvms (moved under the workspace).
#
# Inputs (env): protocheck (the package); fakeBroker and fakeMcp (this
# directory's g3-fake-broker.py and fake-research-agent-mcp-bootstrap.py).
set -uo pipefail
fakeBroker=${fakeBroker:-$(dirname "$0")/g3-fake-broker.py}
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

OK_BODY='{"status": "ok", "scraper_capability": "broker"}'

# g3 <name>: run G3 against $G=$PWD/g3/<name>; sets RC, output in $G/out.
# Knobs (env, reset after each run):
#   GUEST     what the guest's .guest-protocol holds (broker-v1), or
#             `unreachable` (ssh exits 255)
#   STATUS    the broker's /admin/health status line (200 OK); `down`: no
#             broker listening
#   BODY      its body ({"status": "ok", "scraper_capability": "broker"})
#   PENDING   a VM whose `next` differs from its `current`
#   BEHIND    a VM whose `booted` differs from its `current` (approved, not
#             yet restarted onto it)
#   NOBOOT    a VM with no `booted` link (stopped: microvm-set-booted@'s
#             stop removes it)
#   SETUP     a function run with $G set before G3 (live MCP processes)
g3() {
  G=$PWD/g3/$1
  mkdir -p "$G/run" "$G/stubs" "$G/home"
  local vm
  for vm in scraper research-agent; do
    mkdir -p "$G/microvms/$vm" "$G/$vm-runner" "$G/$vm-other"
    ln -s "$G/$vm-runner" "$G/microvms/$vm/current"
    if [ "${PENDING:-}" = "$vm" ]; then
      ln -s "$G/$vm-other" "$G/microvms/$vm/next"
    else
      ln -s "$G/$vm-runner" "$G/microvms/$vm/next"
    fi
    if [ "${BEHIND:-}" = "$vm" ]; then
      ln -s "$G/$vm-other" "$G/microvms/$vm/booted"
    elif [ "${NOBOOT:-}" != "$vm" ]; then
      ln -s "$G/$vm-runner" "$G/microvms/$vm/booted"
    fi
  done
  printf '%s\n' "${GUEST:-broker-v1}" > "$G/guest"
  # The guest, as the MCP's probe reaches it: the remote command's output,
  # or ssh's own 255. Its argv is recorded for the case to read.
  printf '#!%s\nprintf "%%s\\n" "$*" > "%s/ssh-argv"\n[ "$(cat "%s/guest")" = unreachable ] && exit 255\ncat "%s/guest"\n' \
    "$(command -v bash)" "$G" "$G" "$G" > "$G/stubs/ssh"
  chmod +x "$G/stubs/ssh"
  local broker=""
  if [ "${STATUS:-}" != down ]; then
    "$py" "$fakeBroker" "$G/admin.sock" "${STATUS:-200 OK}" "${BODY:-$OK_BODY}" &
    broker=$!
    for _ in $(seq 100); do [ -S "$G/admin.sock" ] && break; sleep 0.05; done
    [ -S "$G/admin.sock" ] || fail "g3-$1: precondition: the fake broker never listened"
  fi
  sed -e "s|\"jonathan\"|\"$(id -un)\"|" -e "s|/var/lib/microvms/|$G/microvms/|g" "$bin" > "$G/g3.py"
  [ -z "${SETUP:-}" ] || "$SETUP"
  env PATH="$G/stubs:$PATH" HOME="$G/home" XDG_RUNTIME_DIR="$G/run" \
    RESEARCH_BROKER_ADMIN="$G/admin.sock" "$py" "$G/g3.py" > "$G/out" 2>&1
  RC=$?
  [ -z "$broker" ] || { kill "$broker"; wait "$broker" 2>/dev/null; }
  unset GUEST STATUS BODY PENDING BEHIND NOBOOT SETUP
}
fails() { [ "$RC" = 1 ] && grep -qx "G3 FAIL" "$G/out" && grep -qF "FAIL $1" "$G/out"; }
only_fail() { [ "$(grep -c '^FAIL ' "$G/out")" = 1 ]; }

# Every check passes: the guest speaks broker-v1, the broker reads the
# scraper as broker-capable, no roll is pending, no MCP process runs.
g3 pass
[ "$RC" = 0 ] && grep -qx "G3 PASS" "$G/out" || fail "g3-pass: rc=$RC, want a pass"
grep -qx "ok   research VM guest answers broker-v1" "$G/out" || fail "g3-pass: no guest ok line"
grep -qx "ok   the broker reads the scraper as broker-capable" "$G/out" || fail "g3-pass: no scraper ok line"
grep -qx "examined 0 MCP process(es) of uid $(id -u)" "$G/out" || fail "g3-pass: the examined count is not stated"
# Asked as the MCP asks: agent@127.0.0.1:2223, the agenix key, the guest's
# own marker file.
grep -qF -- "-i /run/agenix/research-agent-host-key -p 2223 " "$G/ssh-argv" \
  && grep -qF "agent@127.0.0.1 cat /workspace/scripts/.guest-protocol" "$G/ssh-argv" \
  || fail "g3-pass: the guest was not asked as the MCP asks it: $(cat "$G/ssh-argv")"
echo "g3-pass: PASS with every check ok: ok"

# A pre-broker guest: its answer is compared, never echoed (the guest is
# untrusted).
GUEST="broker-v0 guest-says-hello" g3 guest-pre-broker
fails "research VM guest: pre-broker" && only_fail || fail "g3-guest-pre-broker: rc=$RC, want a refusal naming the guest alone"
grep -q "guest-says-hello" "$G/out" && fail "g3-guest-pre-broker: the guest's answer reached G3's output"
GUEST=unreachable g3 guest-unreachable
fails "research VM guest: unreachable" || fail "g3-guest-unreachable: rc=$RC, want a refusal"
echo "g3-guest: FAIL on a pre-broker or unreachable guest, its answer never echoed: ok"

# The scraper as the broker reads it: legacy (a pre-broker scraper), the
# field missing (a broker that does not report it), the broker down or not
# answering 200: each refuses.
BODY='{"status": "ok", "scraper_capability": "legacy"}' g3 scraper-legacy
fails "scraper capability: legacy" && only_fail || fail "g3-scraper-legacy: rc=$RC, want a refusal naming the scraper alone"
BODY='{"status": "ok"}' g3 scraper-missing
fails "scraper capability: missing" || fail "g3-scraper-missing: rc=$RC, want a refusal"
BODY='{"status": "ok", "scraper_capability": "x-attacker-text"}' g3 scraper-other
fails "scraper capability: missing" || fail "g3-scraper-other: rc=$RC, want a refusal"
grep -q "x-attacker-text" "$G/out" && fail "g3-scraper-other: an unknown capability value reached G3's output"
STATUS=down g3 broker-down
fails "scraper capability: unreadable (FileNotFoundError)" || fail "g3-broker-down: rc=$RC, want a refusal"
STATUS="503 Service Unavailable" g3 broker-503
fails "scraper capability: unreadable (ValueError)" || fail "g3-broker-503: rc=$RC, want a refusal"
echo "g3-scraper: FAIL on a legacy, unreported or unreadable scraper capability: ok"

# A roll pending: what a switch staged is not what a roll approved.
for vm in scraper research-agent; do
  PENDING=$vm g3 "pending-$vm"
  fails "$vm: a roll is pending (current != next)" && only_fail || fail "g3-pending-$vm: rc=$RC, want a refusal naming $vm alone"
done
echo "g3-pending: FAIL on either VM's pending roll: ok"

# A roll not done (#444 EGUQ7): `current` == `next`, the VM still booted on
# the runner before (the roll promoted and has not restarted, or its restart
# gave up). The roll's own rule (need(): booted != current is a roll
# needed), so G3 must not pass on it. And a VM with no `booted` at all (not
# running) cannot be shown to run what the roll approved: fail closed.
for vm in scraper research-agent; do
  BEHIND=$vm g3 "behind-$vm"
  fails "$vm: a roll is pending (booted != current)" && only_fail || fail "g3-behind-$vm: rc=$RC, want a refusal naming $vm alone"
  NOBOOT=$vm g3 "noboot-$vm"
  fails "$vm: no booted runner" && only_fail || fail "g3-noboot-$vm: rc=$RC, want a refusal naming $vm alone"
done
echo "g3-booted: FAIL on either VM booted off its approved runner, or not booted: ok"

# Check 1: a live MCP process (FAKE, started as the wrapper starts the
# bootstrap) holds the gate shut until it carries a marker with its own
# start tick, as research-agent's mcp_marker.py writes it.
fake_mcp() {
  "$py" "$fakeMcp" &
  FAKE=$!
  for _ in $(seq 100); do grep -qa research-agent-mcp-bootstrap "/proc/$FAKE/cmdline" 2>/dev/null && break; sleep 0.05; done
}
mark_fake() {
  local st rest
  st=$(cat "/proc/$FAKE/stat"); rest=${st##*)}
  # Field 22 (start tick) is the 20th after the comm's closing paren.
  # shellcheck disable=SC2086
  set -- $rest
  mkdir -p "$G/run/research-agent-mcp"
  printf '%s\n' "$((${20} + ${MARK_OFFSET:-0}))" > "$G/run/research-agent-mcp/$FAKE"
}
mcp_unmarked() { fake_mcp; }
mcp_marked() { fake_mcp; mark_fake; }
mcp_stale() { fake_mcp; MARK_OFFSET=-1 mark_fake; }
SETUP=mcp_unmarked g3 mcp-unmarked
kill "$FAKE"; wait "$FAKE" 2>/dev/null
grep -qx "examined 1 MCP process(es) of uid $(id -u)" "$G/out" || fail "g3-mcp-unmarked: precondition: G3 did not examine the one MCP process"
fails "pid $FAKE: no protocol marker" && only_fail || fail "g3-mcp-unmarked: rc=$RC, want a refusal naming the process alone"
SETUP=mcp_stale g3 mcp-stale
kill "$FAKE"; wait "$FAKE" 2>/dev/null
fails "pid $FAKE: marker" || fail "g3-mcp-stale: rc=$RC: a marker with another start tick passed"
SETUP=mcp_marked g3 mcp-marked
kill "$FAKE"; wait "$FAKE" 2>/dev/null
[ "$RC" = 0 ] || fail "g3-mcp-marked: rc=$RC: a marked MCP process must pass"
grep -qx "ok   pid $FAKE: protocol marker present" "$G/out" || fail "g3-mcp-marked: the process is not reported ok"
echo "g3-mcp: FAIL on an unmarked or stale-marked MCP process, PASS once marked: ok"
