"""research-mcp-protocheck: gate G3 of the egress-broker switchover.

Passes (exit 0) only when
  1. every live research-agent MCP python process of this user has a
     protocol marker $XDG_RUNTIME_DIR/research-agent-mcp/<pid> holding
     exactly its own kernel start tick (written by the dual-mode
     server.py; a pre-pull process writes none; a missing, unreadable,
     malformed or mismatching marker fails),
  2. the research VM's guest answers `broker-v1`, asked as the MCP asks it
     on every attempt (ssh, `cat /workspace/scripts/.guest-protocol`).
     A pre-broker guest fails every broker-only dial closed,
  3. the broker reads the scraper it serves as broker-capable: its
     GET /admin/health reports `scraper_capability` "broker". A
     pre-broker scraper has a 64 KiB body cap and no nav gate,
  4. no roll is pending: each VM's `next`, `current` and `booted` name the
     same runner (the roll's own rule, research-vm-roll.sh need()). A VM
     with no `booted` (not running) fails closed: nothing shows it runs
     what the roll approved.
Checks 2 and 3 ask the live components now, so they hold whatever any log
kept. Unreachable or unreadable state fails closed. Run as jonathan.
"""
import json
import os
import pwd
import socket
import subprocess
import sys

# As jonathan or not at all: any other user scans its own processes and an
# empty marker dir and would print PASS having examined nothing.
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
failures = []
passed = []
examined = 0  # MCP processes of this user found, whatever their verdict


def is_mcp(argv):
    if not argv or not os.path.basename(argv[0]).startswith(b"python"):
        return False
    if any(a.endswith(b"research-agent-mcp-bootstrap.py") for a in argv):
        return True
    return any(a == b"-m" and b == b"mcp_server.server" for a, b in zip(argv, argv[1:]))


def start_ticks(pid):
    # Field 22 of /proc/<pid>/stat (clock ticks since boot); comm may
    # hold spaces and parens, so split after the last ')'. Same parse
    # as research-agent mcp_server/mcp_marker.py, which writes it.
    with open(f"/proc/{pid}/stat", encoding="ascii", errors="replace") as f:
        return int(f.read().rsplit(")", 1)[1].split()[19])


# ---- 1. every live MCP process is new code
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
    # Live only on an exact start-time match (fail closed): the marker
    # holds the start tick its writer read for itself, so a reused PID or
    # a rewritten marker cannot pass, whatever its mtime says.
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
    passed.append(pid)

# ---- 2. the guest speaks broker-v1: the MCP's probe (research-agent
# mcp_server/server.py, _guest_protocol), with its ssh settings and their
# environment overrides (_ssh_settings; the known_hosts under jonathan's
# home whatever HOME says, as runuser keeps root's). The guest is
# untrusted: its answer is compared, never printed.
env = os.environ.get
ssh = ["ssh", "-i", env("RESEARCH_SSH_KEY") or "/run/agenix/research-agent-host-key",
       "-p", env("RESEARCH_SSH_PORT") or "2223",
       "-o", "BatchMode=yes", "-o", "ConnectTimeout=10",
       "-o", "StrictHostKeyChecking=accept-new",
       "-o", "UserKnownHostsFile=" + (env("RESEARCH_SSH_KNOWN_HOSTS") or os.path.join(pwd.getpwuid(uid).pw_dir, ".cache/research-agent/known_hosts")),
       f"{env('RESEARCH_SSH_USER') or 'agent'}@{env('RESEARCH_SSH_HOST') or '127.0.0.1'}",
       "cat /workspace/scripts/.guest-protocol 2>/dev/null; exit 0"]
try:
    r = subprocess.run(ssh, stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
    guest = "unreachable" if r.returncode else "broker-v1" if r.stdout.strip() == b"broker-v1" else "pre-broker"
except (OSError, subprocess.TimeoutExpired):
    guest = "unreachable"
if guest == "broker-v1":
    print("ok   research VM guest answers broker-v1")
else:
    failures.append(f"research VM guest: {guest} (broker-only would fail every dial to it closed)")

# ---- 3. the scraper, as the broker reads it: GET /admin/health on the
# admin socket the MCP registers runs on (RESEARCH_BROKER_ADMIN, as there).
admin = env("RESEARCH_BROKER_ADMIN") or "/run/research-broker/admin.sock"
try:
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(30)
        s.connect(admin)
        s.sendall(b"GET /admin/health HTTP/1.0\r\nHost: broker\r\n\r\n")
        raw = b"".join(iter(lambda: s.recv(65536), b""))
    head, _, body = raw.partition(b"\r\n\r\n")
    if head.split(b"\r\n", 1)[0].split()[1:2] != [b"200"]:
        raise ValueError("not 200")
    cap = json.loads(body).get("scraper_capability")
    cap = cap if cap in ("broker", "legacy", "unknown") else "missing"
except (OSError, ValueError, AttributeError) as e:
    cap = f"unreadable ({type(e).__name__})"
if cap == "broker":
    print("ok   the broker reads the scraper as broker-capable")
else:
    failures.append(f"scraper capability: {cap}, from {admin} /admin/health (broker-only would meet a pre-broker scraper)")

# ---- 4. every VM runs what the last roll approved, and nothing is staged
# that a roll has not approved: next == current == booted, as need() asks.
for vm in ("scraper", "research-agent"):
    state = f"/var/lib/microvms/{vm}"
    nxt, cur = (os.path.realpath(f"{state}/{w}") for w in ("next", "current"))
    if nxt != cur:
        failures.append(f"{vm}: a roll is pending (current != next); run G3 again once it is done")
    elif not os.path.lexists(f"{state}/booted"):
        failures.append(f"{vm}: no booted runner (microvm@{vm} not running); start it, let its roll finish, run G3 again")
    elif os.path.realpath(f"{state}/booted") != cur:
        failures.append(f"{vm}: a roll is pending (booted != current); run G3 again once it is done")

for p in passed:
    print(f"ok   pid {p}: protocol marker present")
for msg in failures:
    print(f"FAIL {msg}")
# The count in both outcomes: 0 is legitimate, but a run that inspected
# nothing must not read like one that inspected everything.
print(f"examined {examined} MCP process(es) of uid {uid}")
print("G3 PASS" if not failures else "G3 FAIL")
sys.exit(1 if failures else 0)
