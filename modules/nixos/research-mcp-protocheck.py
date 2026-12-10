"""research-mcp-protocheck: gate G3 of the egress-broker switchover.

Passes (exit 0) only when
  1. every live research-agent MCP python process of this user has a
     protocol marker $XDG_RUNTIME_DIR/research-agent-mcp/<pid> holding
     exactly its own kernel start tick (written by the dual-mode
     server.py; a pre-pull process writes none; a missing, unreadable,
     malformed or mismatching marker fails), and writes check 2's log:
     research-agent-mcp's wrapper resolves the log its server writes as
     that server.py does (below) and labels the python command line with
     it, `-X research_agent_log=<path>`; a process without the label (not
     started by the wrapper) or labelled with another log fails. Its
     environ is no way to tell: the bootstrap makes it non-dumpable,
  2. server.log (with its logrotate rotations .1 to .9) reaches back over
     the whole window and holds no `mode=legacy` dial inside it. The log
     is where research-agent's server.py writes it: $RESEARCH_AGENT_LOG,
     else $XDG_STATE_HOME/research-agent/server.log, else
     ~/.local/state/research-agent/server.log. Its lines are stamped in
     UTC with an explicit offset (`...Z`, research-agent 195477c on);
     the window is compared as instants, so a local clock change (DST)
     neither hides a dial nor fakes coverage. A stamped line without an
     offset has no known instant: it fails the check. Defense in depth:
     checks 1 and 4 do not depend on any log line surviving,
  3. the scraper microVM runs the code the host is switched to: the
     workspace source of its `booted`, `current` and `next` runners
     (its microvm state directory: what it booted, what its drained roll
     approved, what the switch staged) is one store path. broker-only
     sends every call through the broker, which must not meet an older
     scraper (a pre-broker one has a 64 KiB body cap and no nav gate);
     its drained roll may be deferred for a while,
  4. the research microVM runs the code the host is switched to, read
     the same way. Its guest code, scripts/.guest-protocol included (what
     the MCP's guest probe reads), is its /workspace share, not its
     runner closure. A guest still pre-broker makes every dial
     `mode=legacy reason=guest-pre-broker` now and fails every call
     closed under broker-only. And it runs the scraper's code: the two
     VMs' sources are one store path (the roll's order; the scraper's
     share is <src>/scraper).
Checks 3 and 4 read all six links once, resolve each source from the
runner read then, and read the links again at the end: any change (a
switch, a roll, a start outside the roll meanwhile) fails, so the pass
describes one instant.
Unreadable state fails closed. Run as jonathan.

Known limitation: check 2 reads one log, and check 1 holds every LIVE MCP
process to it. A session that logged elsewhere (its own
RESEARCH_AGENT_LOG or XDG_STATE_HOME) and has exited left no process to
read a label from, and its dials are not seen here; a live one fails
check 1, and checks 1 and 4 hold whatever any log kept.
"""
import argparse
import os
import pwd
import re
import sys
import time
from datetime import datetime, timezone

ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
ap.add_argument("--window-hours", type=float, default=24.0)
args = ap.parse_args()

# As jonathan or not at all: any other user scans its own processes and
# an empty marker dir, and with RESEARCH_AGENT_LOG at the real log would
# print PASS having examined nothing.
try:
    want_uid = pwd.getpwnam("jonathan").pw_uid
except KeyError:
    print("G3 FAIL: no user jonathan on this host")
    sys.exit(1)
if os.geteuid() != want_uid:
    print(f"G3 FAIL: must run as jonathan (uid {want_uid}), not euid {os.geteuid()}")
    sys.exit(1)
uid = want_uid
rundir = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{uid}"
markers = os.path.join(rundir, "research-agent-mcp")
# The path research-agent's server.py (_default_log_path) writes; an
# empty XDG_STATE_HOME counts as unset, as there.
log = os.environ.get("RESEARCH_AGENT_LOG") or os.path.join(
    os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"),
    "research-agent", "server.log")
failures = []
passed = []
examined = 0  # MCP processes of this user found, whatever their verdict

# Checks 3 and 4 judge one instant: every runner link read now, once;
# read again at the end (below).
VMS = ("scraper", "research-agent")
LINKS = ("booted", "current", "next")


def link_path(vm, r):
    return f"/var/lib/microvms/{vm}/{r}"


def read_links():
    out = {}
    for vm in VMS:
        for r in LINKS:
            path = link_path(vm, r)
            try:
                out[(vm, r)] = os.path.join(os.path.dirname(path), os.readlink(path))
            except OSError as e:
                out[(vm, r)] = f"<unreadable: {type(e).__name__}>"
    return out


snapshot = read_links()


def is_mcp(argv):
    if not argv or not os.path.basename(argv[0]).startswith(b"python"):
        return False
    if any(a.endswith(b"research-agent-mcp-bootstrap.py") for a in argv):
        return True
    return any(a == b"-m" and b == b"mcp_server.server" for a, b in zip(argv, argv[1:]))


LOG_LABEL = b"research_agent_log="


def log_label(argv):
    # The log the process's server writes, as research-agent-mcp's wrapper
    # labels it: `-X research_agent_log=<path>` on the python command line
    # (it exports RESEARCH_AGENT_LOG as that path). Its environ cannot be
    # read: the bootstrap makes the process non-dumpable. The first label
    # is the wrapper's (the caller's arguments follow the bootstrap).
    for i, a in enumerate(argv):
        opt = (argv[i + 1] if i + 1 < len(argv) else b"") if a == b"-X" else a[2:] if a.startswith(b"-X") else b""
        if opt.startswith(LOG_LABEL):
            return os.fsdecode(opt[len(LOG_LABEL):])
    return None


def start_ticks(pid):
    # Field 22 of /proc/<pid>/stat (clock ticks since boot); comm may
    # hold spaces and parens, so split after the last ')'. Same parse
    # as research-agent mcp_server/mcp_marker.py, which writes it.
    with open(f"/proc/{pid}/stat", encoding="ascii", errors="replace") as f:
        return int(f.read().rsplit(")", 1)[1].split()[19])


for pid in sorted((p for p in os.listdir("/proc") if p.isdigit()), key=int):
    try:
        if os.stat(f"/proc/{pid}").st_uid != uid:
            continue
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            argv = [a for a in f.read().split(b"\0") if a]
        if not is_mcp(argv):
            continue
        examined += 1
        ticks = start_ticks(pid)
    except (FileNotFoundError, ProcessLookupError):
        continue  # gone: not live
    except (OSError, IndexError, ValueError) as e:
        # A process of this user we cannot read is not proven new.
        failures.append(f"pid {pid}: unreadable ({type(e).__name__}); cannot prove it is not legacy-capable")
        continue
    # Live only on an exact start-time match (fail closed): the
    # marker holds the start tick its writer read for itself, so a
    # reused PID or a rewritten marker cannot pass, whatever its mtime
    # or the wall clock says.
    marker = os.path.join(markers, pid)
    try:
        with open(marker, encoding="ascii") as f:
            recorded = int(f.read().strip())
    except FileNotFoundError:
        failures.append(f"pid {pid}: no protocol marker {marker} (pre-pull server.py, legacy-capable)")
        continue
    except (OSError, ValueError, UnicodeDecodeError) as e:
        failures.append(f"pid {pid}: marker {marker} unreadable or malformed ({type(e).__name__})")
        continue
    if recorded != ticks:
        failures.append(f"pid {pid}: marker {marker} records start tick {recorded}, process started at {ticks} (reused PID or stale marker)")
        continue
    # Its dials are in check 2's log only if it writes that log.
    label = log_label(argv)
    if label is None:
        failures.append(f"pid {pid}: no log label (-X {LOG_LABEL.decode()}<path>, from research-agent-mcp's wrapper): where it logs its dials is unknown")
        continue
    if os.path.normpath(label) != os.path.normpath(os.path.abspath(log)):
        failures.append(f"pid {pid}: logs to {label}, not {log} (check 2's log): its dials are not seen here; end that session and run G3 again")
        continue
    passed.append(pid)


# Instants, not wall-clock strings: lines are stamped in UTC with the
# offset written out; the cutoff is an aware UTC datetime.
def utc(dt):
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


cutoff = datetime.fromtimestamp(time.time() - args.window_hours * 3600, timezone.utc)
# A stamp is the date and time at the start of a line; the offset is
# optional HERE so that a stamp without one is seen (and refused), not
# skipped as an unstamped line.
stamp = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?)(Z|[+-]\d\d:?\d\d)? ")
legacy = re.compile(r"(^|\s)mode=legacy(\s|$)")
oldest = None
hits = []
for path in [log] + [f"{log}.{i}" for i in range(1, 10)]:
    try:
        f = open(path, encoding="utf-8", errors="replace")
    except FileNotFoundError:
        continue
    naive = []
    with f:
        for line in f:
            m = stamp.match(line)
            if not m:
                continue
            if not m.group(2):
                naive.append(line.rstrip())
                continue
            try:
                ts = datetime.fromisoformat(m.group(1) + m.group(2))
            except ValueError:
                naive.append(line.rstrip())
                continue
            if oldest is None or ts < oldest:
                oldest = ts
            if ts >= cutoff and legacy.search(line):
                hits.append(f"{path}: {line.rstrip()}")
    if naive:
        failures.append(f"{path}: {len(naive)} line(s) stamped without a UTC offset (or unparseable), their instant unknown; first: {naive[0]}")
if oldest is None or oldest > cutoff:
    failures.append(f"{log}: covers {'nothing' if oldest is None else 'only since ' + utc(oldest)}, not the whole {args.window_hours:g} h window (since {utc(cutoff)})")
for h in hits:
    failures.append(f"mode=legacy dial inside the window: {h}")
if oldest is not None and oldest <= cutoff and not hits:
    print(f"ok   server.log: no mode=legacy dial in the {args.window_hours:g} h window since {utc(cutoff)} ({log} and its rotations reach back to {utc(oldest)})")


def workspace_src(vm, runner):
    # The store path <vm>'s <runner> mounts as /workspace (the research
    # VM's share is <src>, the scraper's <src>/scraper); the same
    # reading as the roll's src_of. Read through the runner the
    # snapshot holds, not the link: the link may have moved since.
    path = f"{link_path(vm, runner)}/share/microvm/virtiofs/workspace/source"
    target = snapshot[(vm, runner)]
    try:
        with open(f"{target}/share/microvm/virtiofs/workspace/source", encoding="utf-8") as f:
            parts = f.read().strip().split("/")
    except (OSError, UnicodeDecodeError) as e:
        return None, f"{path} unreadable ({type(e).__name__})"
    if len(parts) < 4 or parts[:3] != ["", "nix", "store"] or not parts[3]:
        return None, f"{path} names no store path"
    return "/".join(parts[:4]), None


code = {}  # vm: the one source its three runners mount, when they agree
for vm, name, why in (
        ("scraper", "scraper", "the broker would meet an older scraper"),
        ("research-agent", "research VM", "its guest may still be pre-broker, and broker-only fails every dial to it closed")):
    booted, err_b = workspace_src(vm, "booted")
    current, err_c = workspace_src(vm, "current")
    nxt, err_n = workspace_src(vm, "next")
    if err_b or err_c or err_n:
        failures.append(f"{name}: cannot prove it runs current code: {err_b or err_c or err_n}")
    elif booted != current:
        failures.append(f"{name}: booted code {booted} != current {current} (its drained roll has not run; {why})")
    elif current != nxt:
        failures.append(f"{name}: current code {current} != next {nxt} (the switch staged code its drained roll has not approved; {why})")
    else:
        code[vm] = current
        print(f"ok   {name} runs current code {current}")
# Both VMs on the one source, as the roll orders them (the research VM's
# runner mounts the store path the scraper's mounts <src>/scraper of).
if len(code) == 2 and code["research-agent"] != code["scraper"]:
    failures.append(f"research VM code {code['research-agent']} != the scraper's {code['scraper']} "
                    "(each VM's runners agree, the two VMs do not: the research VM's roll follows the scraper's; broker-only needs both on one code)")

# The end of the one instant checks 3 and 4 describe.
moved = [f"{vm}/{r} {snapshot[(vm, r)]} -> {now}"
         for (vm, r), now in read_links().items() if now != snapshot[(vm, r)]]
if moved:
    failures.append(f"runner links changed during the check: {'; '.join(moved)} (run G3 again once switches and rolls are done)")

for p in passed:
    print(f"ok   pid {p}: protocol marker present")
for msg in failures:
    print(f"FAIL {msg}")
# The count in both outcomes: 0 is legitimate, but a run that inspected
# nothing must not read like one that inspected everything.
print(f"examined {examined} MCP process(es) of uid {uid}")
print("G3 PASS" if not failures else "G3 FAIL")
sys.exit(1 if failures else 0)
