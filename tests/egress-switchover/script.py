# testScript of vm-egress-switchover (tests/egress-switchover.nix). The .nix
# file prepends `LANE_SRCS` ({"old"|"new"|"new2": <the pin's research-agent
# src>}) and `LANE` ({"keyValues": [8 test key values], "keyedHosts": [...],
# "agentGlobal": <agent's address towards the internet>}) and `LANE_EBAY`
# ({"id", "secret", "rotatedSecret"}: T4k's eBay keyset) and `LANE_RUNNERS`
# ({vm: {runner: [phase, ...]}}: each host phase's declared runner, for
# vmctl.py via /run/lane-ctl/runners.json).
#
# Code moves as in production (§12.5, store-pinned lane spec): every code
# step is a switch into the host specialisation <era>-<code>, and a guest
# sees the new src only at its roll.
import base64
import hashlib
import json
import re
import time

C = LANE  # noqa: F821 (defined by the prelude)
SRC = LANE_SRCS  # noqa: F821
EBAY = LANE_EBAY  # noqa: F821
KEYED = set(C["keyedHosts"])
# The canaries fake_agent.py's canaries() runs for a broker-mode `canary`
# plan; each must come back `refused` (loadgen.py holds the same tuple).
CANARIES = ("canary_render", "canary_goto", "canary_opaque_fill", "canary_template", "canary_exa_query")
# The 8 exact test key values. Never grep for the bare `LANEKEY-` prefix:
# fake_agent.py carries it as KEY_MARK and sits in the src the agent
# mounts as /workspace, so a prefix grep matched the marker's own
# definition (b10 T5). -a: /proc/*/environ is NUL-separated.
KEYS = C["keyValues"]
assert len(KEYS) == 8, KEYS
# T4k's rotated eBay secret is a key value too, wherever the jail looks.
KEYGREP = "grep -lsaF " + " ".join(f"-e {k}" for k in [*KEYS, EBAY["rotatedSecret"]])
REPORTS = "/home/jonathan/Repos/research-agent/reports"
# Where research-agent writes it since ff8337f (WatchedFileHandler, no
# in-process rotation; stamps in UTC with the Z since 195477c, which G3
# requires): $XDG_STATE_HOME/research-agent/server.log, and the
# lane's MCP processes have no XDG_STATE_HOME. logrotate (research-vm-roll.nix)
# renames it to .1 .. .9; every whole-run read below reads all of them.
LOG = "/home/jonathan/.local/state/research-agent/server.log"
LOGS = f"{LOG} {LOG}.[1-9]"
ADMIN = "/run/research-broker/admin.sock"
CODE_LINK = "/etc/research-broker/code"
SLOT0 = "/home/jonathan/.cache/research-agent/agent.lock.0"
BROKER_UNITS = ("research-broker.socket", "research-broker-admin.socket", "research-broker.service")
MARK = {}


def key_hits(node, where):
    """Files under `where` holding any of the 8 key values, by name."""
    return node.succeed(f"{KEYGREP} {where} || true").strip()


def say(msg):
    print(f"=== lane: {msg}", flush=True)


def now():
    return float(host.succeed("date +%s.%N").strip())


def set_step(s):
    host.succeed(f"echo {s} > /run/lane-ctl/step")
    MARK[s] = now()
    say(f"step {s}")


REC_KEYS = {"mcp", "id", "step", "ok"}  # loadgen's emit() writes these on every path


def records():
    # Once (0788b68 gate run 2, T6c) a read held a line that parsed as a dict
    # without "step" (KeyError in wait_ok). No producer writes one: emit() is
    # the only writer, one O_APPEND write per record, every record carries
    # REC_KEYS, and a torn tail cannot parse (it lacks the closing brace).
    # Cause unproven, so: keep the evidence, retry a read that has such a
    # line, and fail only if it persists, with what the files themselves
    # hold (a line in the files = a producer bug; none = the read was bad).
    for attempt in range(3):
        # base64 of our own, one line per file: the driver decodes output
        # with errors="replace", and an odd line's exact bytes are the
        # evidence. Per file, so a file's unterminated tail never runs into
        # the next file's first line.
        files = host.succeed("for f in /var/log/switchover/*.jsonl; do "
                             "[ -e \"$f\" ] && base64 -w 0 \"$f\" && echo; done; true").split()
        rs, odd = [], []
        for raw in map(base64.b64decode, files):
            lines = raw.split(b"\n")
            for i, line in enumerate(lines):
                try:
                    r = json.loads(line)
                except ValueError:
                    if i == len(lines) - 1:
                        continue  # the unterminated tail: being appended right now (or empty)
                    odd.append(line)  # a whole line that does not parse: no record of emit()'s
                    continue
                if isinstance(r, dict) and REC_KEYS <= r.keys():
                    rs.append(r)
                else:
                    odd.append(line)
        if not odd:
            return rs
        on_disk = base64.b64decode(host.execute(
            "{ grep -Hn -v '\"step\": ' /var/log/switchover/*.jsonl || true; } | head -c 4000 | base64 -w 0")[1])
        say(f"records: read {attempt + 1} holds {len(odd)} whole line(s) that are no loadgen record "
            f"(raw bytes): " + "; ".join(f"len={len(x)} {x[:1200]!r}" for x in odd[:3])
            + f" | on disk without \"step\" (raw bytes): {on_disk!r}")
    raise AssertionError("records: lines that are no loadgen record in 3 reads running (see the say lines above)")


def xfail(r):
    return (r.get("req") or "").startswith("xfail-")


# The only calls that may fail closed, and why (each a driven xfail- request).
EXPECTED_UNAVAILABLE = {
    "xfail-t5b": "broker-absent",          # broker-only, units stopped by hand
    "xfail-wrong-order": "broker-absent",  # broker-only, code^-1 before B^-1
    "xfail-g2inv-t6b": "legacy-no-keys",   # legacy-ok, keyless MCP after code^-1
}


def failed(r):
    return not r["ok"] and not xfail(r)


def check_no_failures(where):
    bad = [r for r in records() if failed(r)]
    if bad:
        rid = bad[0]["id"]
        agent.execute(f"ls -la /out | tail -n 5 >&2; cat /out/{rid}.md >&2; "
                      f"journalctl -t research-agent -n 20 -o cat >&2")
        host.execute(f"ls -la {REPORTS} | tail -n 5 >&2; tail -n 30 {LOG} >&2")
    assert not bad, f"{where}: {len(bad)} failed call(s): " + json.dumps(bad[:4], indent=1)


def wait_ok(step, n, mcp=None, mode=None, timeout=900, starve_s=None):
    deadline = time.time() + timeout
    t_start = time.time()
    attempted0 = progress(mcp).get("attempted", 0) if mcp else None
    locked_seen, starve_since = None, time.time()
    while True:
        rs = [r for r in records() if r["step"] == step and r["ok"] and not r.get("req")
              and (mcp is None or r["mcp"] == mcp) and (mode is None or r.get("mode") == mode)]
        if len(rs) >= n:
            return rs
        check_no_failures(f"{step} (waiting for {n} ok calls)")
        if mcp and starve_s:
            # Starvation, named apart from a wrong answer and from a hung
            # dial: calls of `mcp` wait for a VM slot and none is granted to
            # it for `starve_s` (the clock restarts whenever one is, or none waits).
            try:
                p = progress(mcp)
            except ValueError:
                p = None  # the progress file being rewritten right now
            if p is not None:
                locked, waiting = p.get("locked", 0), p.get("attempted", 0) - p.get("locked", 0)
                if locked != locked_seen or waiting <= 0:
                    locked_seen, starve_since = locked, time.time()
                elif time.time() - starve_since > starve_s:
                    state = host.succeed("grep -H . /var/log/switchover/*.inflight "
                                         "/var/log/switchover/*.progress || true").strip()
                    raise AssertionError(
                        f"{step}: {mcp} STARVED by a `polling` (pre-#52) competitor: {waiting} call(s) "
                        f"waited over {starve_s}s for a VM slot and none was granted to {mcp} "
                        f"(not a wrong answer: no call ran); per-MCP in flight and progress: {state!r}")
        # Precondition of this 120 s fast-fail: no concurrent step may hold
        # every worker idle for >120 s while a wait_ok(mcp=...) runs (a
        # request's or a pause's hold.* file does exactly that), or this
        # misreads a legitimate wait as "nothing attempted".
        if mcp and time.time() - t_start > 120:
            # Fail fast on the harness case: the MCP started no call at all,
            # and has none in flight. Waiting for a slot or for a dial counts
            # as attempted, and is left to the full timeout.
            p = progress(mcp)
            if p.get("attempted", 0) == attempted0 and inflight_of(mcp) == 0:
                raise AssertionError(f"{step}: {mcp} attempted NO call in 120 s and has none in flight "
                                     f"(harness: paused, held, or its workers are not running): {p}")
        if time.time() >= deadline:
            # Say what DID happen in the step (b12 T2c timed out with no
            # way to tell a starved MCP from a hung dial).
            seen = {}
            for r in records():
                if r["step"] == step:
                    k = (r["mcp"], r.get("mode"), r["ok"])
                    seen[k] = seen.get(k, 0) + 1
            state = host.succeed("grep -H . /var/log/switchover/*.inflight "
                                 "/var/log/switchover/*.progress || true").strip()
            raise AssertionError(f"{step}: only {len(rs)} ok call(s) after {timeout}s; "
                                 f"calls in this step by (mcp, mode, ok): {sorted(seen.items(), key=str)}; "
                                 f"per-MCP in flight and progress (attempted/locked/finished, "
                                 f"cumulative): {state!r}")
        time.sleep(5)


def progress(mcp):
    out = host.succeed(f"cat /var/log/switchover/{mcp}.progress 2>/dev/null || true").strip()
    return json.loads(out) if out else {}


def inflight_of(mcp):
    out = host.succeed(f"cat /var/log/switchover/{mcp}.inflight 2>/dev/null || true").strip()
    return int(out or 0)


def spawn(mcp, *extra):
    """A session's MCP process, through the wrapper of the specialisation
    the host is in now (lane-mcp), as a pane spawns it."""
    host.succeed(f"rm -f /var/log/switchover/{mcp}.env.json")
    host.succeed(" ".join(["lane-mcp", mcp, *extra]))
    host.wait_until_succeeds(f"test -s /var/log/switchover/{mcp}.env.json", timeout=120)
    env = mcp_env(mcp)
    say(f"{mcp} spawned from {host.succeed('cat /etc/lane/mcp').strip()}: {env}")
    return env


def mcp_env(mcp):
    """Which of the 8 keys the MCP process holds (loadgen.py's report: the
    bootstrap sets them after exec in a non-dumpable process, so
    /proc/<pid>/environ never shows them)."""
    return json.loads(host.succeed(f"cat /var/log/switchover/{mcp}.env.json"))


def req(mcp, name, plan):
    tmp = f"/run/lane-ctl/{mcp}.req/.{name}"
    host.succeed(f"echo {json.dumps(json.dumps(plan))} > {tmp} && mv {tmp} /run/lane-ctl/{mcp}.req/{name}")


def wait_req(name, timeout=900):
    deadline = time.time() + timeout
    while True:
        rs = [r for r in records() if r.get("req") == name]
        if rs:
            say(f"request {name}: {json.dumps(rs[0])}")
            return rs[0]
        assert time.time() < deadline, f"request {name}: no result after {timeout}s"
        time.sleep(3)


def admission(mcp):
    """`fifo` (#52 queue) or `polling` (research-agent-old), as loadgen read it."""
    out = host.succeed(f"cat /var/log/switchover/{mcp}.admission").strip()
    assert out in ("fifo", "polling"), f"{mcp}.admission: {out!r}"
    return out


def pause(mcp):
    # While `mcp` drains, a hold keeps its waiting calls from starving
    # (loadgen honours /var/log/switchover/hold.*). Only where a `polling`
    # (pre-#52) process takes part, whose waiters back off to 5 s while its
    # workers re-take a freed slot at once (b10 T3: 617 s): a `polling` MCP
    # drains under `hold.all.*` (every MCP's workers stand down), a `fifo`
    # one under `hold.polling.*` (only `polling` workers do; the queue
    # orders it among the `fifo` ones).
    scope = "all" if admission(mcp) == "polling" else "polling"
    hold = f"/var/log/switchover/hold.{scope}.pause.{mcp}"
    host.succeed(f"touch /run/lane-ctl/{mcp}.pause {hold}")
    t0 = now()
    host.wait_until_succeeds(f"grep -qx 0 /var/log/switchover/{mcp}.inflight", timeout=1200)
    host.succeed(f"rm -f {hold}")
    say(f"pause {mcp}: drained in {now() - t0:.1f}s")


def resume(mcp):
    host.succeed(f"rm -f /run/lane-ctl/{mcp}.pause")


def switch(phase):
    out = host.succeed(f"/run/booted-system/specialisation/{phase}/bin/switch-to-configuration test 2>&1")
    say(f"switch into {phase}:\n{out}")
    return out


def units_in(out, prefix):
    names = []
    for line in out.splitlines():
        if line.startswith(prefix):
            names += [u.strip() for u in line[len(prefix):].split(",")]
    return names


STOPPING = "stopping the following units: "
RESTARTING = "restarting the following units: "
RELOADING = "reloading the following units: "
STARTING = "starting the following units: "
# Units the new configuration adds are reported apart from STARTING.
NEW_STARTED = "the following new units were started: "


def restarted_by_switch(out, unit):
    return any(unit in units_in(out, p) for p in (STOPPING, RESTARTING))


def broker_pid():
    return int(host.succeed("systemctl show -P MainPID research-broker.service").strip() or 0)


HANDOVER = "signal 1: reload, handing over ({})"


def handovers():
    """Per reason, how many store-pinned SIGHUP handovers the broker logged."""
    return {why: journal_count("research-broker.service", HANDOVER.format(why))
            for why in ("code changed", "code same")}


def assert_handover(step, out, why, pid0, before, saved0):
    """The switch reloaded (never restarted) the broker, the broker logged a
    `reload, handing over (<why>)` and nothing else, and a new process
    serves: socket activation on the next connection, here an admin probe."""
    assert "research-broker.service" in units_in(out, RELOADING), \
        f"{step}: the switch must RELOAD research-broker.service: {units_in(out, RELOADING)}"
    for u in BROKER_UNITS:
        assert not restarted_by_switch(out, u), f"{step}: the switch stopped or restarted {u}"
    other = "code same" if why == "code changed" else "code changed"
    host.wait_until_succeeds(
        f"test $(journalctl -u research-broker.service -o cat | grep -cF {json.dumps(HANDOVER.format(why))})"
        f" -gt {before[why]}", timeout=300)
    after = handovers()
    assert after == {why: before[why] + 1, other: before[other]}, \
        f"{step}: expected one `{HANDOVER.format(why)}`: before {before}, after {after}"
    host.wait_until_succeeds(
        f"test $(journalctl -u research-broker.service -o cat | grep -c 'state loaded') -gt {saved0}", timeout=300)
    deadline = time.time() + 120
    while True:
        broker_health()
        pid = broker_pid()
        if pid not in (0, pid0) or time.time() > deadline:
            break
        time.sleep(2)
    assert pid not in (0, pid0), f"{step}: no new broker process after the handover (MainPID {pid0} -> {pid})"
    assert journal_count("research-broker.service", "DROPPING") == 0, f"{step}: the handover dropped a run"
    say(f"{step}: `{HANDOVER.format(why)}`; MainPID {pid0} -> {pid}")
    return pid


def ebay_auth_sha(secret):
    """upstream.py's digest of the Authorization header the broker sends
    when it mints an eBay token with this client secret."""
    basic = base64.b64encode(f"{EBAY['id']}:{secret}".encode()).decode()
    return hashlib.sha256(f"Basic {basic}".encode()).hexdigest()[:16]


def link(vm, which):
    return host.succeed(f"readlink /var/lib/microvms/{vm}/{which} || echo none").strip()


def last_ts(unit, pattern):
    """Epoch seconds of the unit's last journal line holding `pattern`."""
    ts = host.succeed(f"journalctl -u {unit} -o short-unix | grep -F -- {json.dumps(pattern)} "
                      "| tail -n 1 | cut -d' ' -f1").strip()
    assert ts, f"no {pattern!r} in {unit}'s journal"
    return float(ts)


NAV_PRESENT = "[broker] scraper nav-gate=present policy-body-max=4194304"
NAV_ABSENT = "[broker] scraper nav-gate=absent"


def broker_browse_meets_gated_scraper(step, since):
    """Drive two broker browses, one after the other. The broker reads the
    scraper's capability once per incarnation, and a reply from a new boot
    drops it, so the first call after a scraper roll may still go out on the
    previous read; the read of THIS scraper (nav-gate present) is logged by
    the next call at the latest: before the second browse's session opened.
    Never absent or unknown in the window (at or after `since`)."""
    rids = []
    for i in (1, 2):
        name = f"{step.lower()}-browse{i}"
        req("new-mcp", name, {"v": "browse", "canary": False, "envcheck": False, "nonce": name})
        r = wait_req(name)
        assert r["ok"] and r["mode"] == "broker", f"{step}: driven broker browse {i}: {r}"
        rids.append(r["id"])
    lines = host.succeed(
        f"journalctl -u research-broker.service -o cat --since @{since} "
        "| grep -E 'scraper (nav-gate|capability)=|POST /v1/scraper/' || true").splitlines()
    opened = [i for i, l in enumerate(lines) if f"run={rids[1]} POST /v1/scraper/session/open 200" in l]
    assert opened, f"{step}: no session/open 200 for run {rids[1]} since @{since}: {lines[-20:]}"
    probes = [l for l in lines[:opened[0]] if "scraper nav-gate=" in l or "scraper capability=" in l]
    say(f"{step}: broker capability reads up to the second browse (run {rids[1]}): {probes}")
    assert any(NAV_PRESENT in l for l in probes), \
        f"{step}: no nav-gate=present read by the second browse: {probes}"
    bad = [l for l in lines if "scraper nav-gate=absent" in l or "scraper capability=unknown" in l]
    assert not bad, f"{step}: the broker met a scraper without the nav gate, or could not read it: {bad}"


def journal_count(unit, pattern):
    return int(host.succeed(
        f"journalctl -u {unit} -o cat | grep -c -- {json.dumps(pattern)} || true").strip() or 0)


def released(vm):
    return int(host.succeed(
        f"journalctl -u research-vm-roll@{vm}.service -o cat | grep -c ': released$' || true").strip())


def released_ts(vm, n):
    """Epoch seconds of the vm roll's n-th `released` line (1-based)."""
    ts = host.succeed(f"journalctl -u research-vm-roll@{vm}.service -o short-unix "
                      f"| grep ': released$' | sed -n {n}p | cut -d' ' -f1").strip()
    assert ts, f"research-vm-roll@{vm} has no {n}th release"
    return float(ts)


def wait_released(vm, before, timeout=900):
    host.wait_until_succeeds(
        f"test $(journalctl -u research-vm-roll@{vm}.service -o cat | grep -c ': released$') -gt {before}",
        timeout=timeout)
    say(host.succeed(f"journalctl -u research-vm-roll@{vm}.service -o cat | tail -n 25"))


def wait_roll_done(vm, timeout=900):
    host.wait_until_fails(f"systemctl is-active --quiet research-vm-roll@{vm}.service", timeout=timeout)


def agent_phase(p):
    agent.wait_until_succeeds(f"grep -qx {p} /run/lane-node/phase", timeout=300)


def dial_line(rid):
    return host.succeed(f"grep -hs 'egress dial id={rid} ' {LOGS} || true").strip()


def log_count(pattern):
    """Lines matching `pattern` in server.log and its rotations."""
    return int(host.succeed(f"cat {LOGS} 2>/dev/null | grep -c -- {json.dumps(pattern)} || true").strip() or 0)


G3 = "runuser -u jonathan -- env XDG_RUNTIME_DIR=/run/user/{uid} research-mcp-protocheck --window-hours {hours}"


def g3(hours):
    rc, out = host.execute(G3.format(uid=UID, hours=hours))
    return rc, out


def scraper_health():
    return json.loads(host.succeed("curl -fsS -m 10 http://127.0.0.1:8123/health"))


def broker_health():
    return json.loads(host.succeed(
        f"runuser -u jonathan -- curl -fsS -m 30 --unix-socket {ADMIN} http://broker/admin/health"))


GCROOT = "/nix/var/nix/gcroots/research-vm-{}-booted-src"


def gcroot(vm):
    return host.succeed(f"readlink {GCROOT.format(vm)} || echo none").strip()


def booted_src(vm):
    """The workspace source microvm@<vm> last booted its node with (vmctl.py
    reads it off the runner and logs it)."""
    return host.succeed(f"journalctl -u microvm@{vm}.service -o cat | grep 'boots with workspace source' "
                        "| tail -n 1 | sed 's/.* source //'").strip()


def no_key_in_guest(where):
    hits = key_hits(agent, "/proc/[0-9]*/environ")
    assert not hits, f"{where}: a test key value in agent process environ(s): {hits}"
    upstream.succeed("test ! -s /var/log/canary")
    say(f"{where}: none of the 8 key values in any agent process environment; /var/log/canary empty")


# ---------------------------------------------------------------- boot
lane = host.shared_dir / "lane"
for d in ("reports", "bearer", "ctl-agent", "ctl-scraper"):
    (lane / d).mkdir(parents=True, exist_ok=True)
    (lane / d).chmod(0o777)

upstream.start()
host.start()
upstream.wait_for_unit("lane-upstream.service")
upstream.wait_for_unit("dnsmasq.service")
host.wait_for_unit("multi-user.target")
host.wait_for_unit("lane-secrets.service")
UID = host.succeed("id -u jonathan").strip()
host.succeed(f"echo {json.dumps(json.dumps(LANE_RUNNERS))} > /run/lane-ctl/runners.json")  # noqa: F821

scraper.start()
agent.start()
for node in (agent, scraper):
    node.wait_for_unit("multi-user.target")
    node.wait_for_unit("lane-nodectl.service")

with subtest("T0 setup: host into base (pre-nixos-A, old pin); both microVMs boot it"):
    host.succeed("echo T0 > /run/lane-ctl/step")
    switch("base")
    for vm in ("research-agent", "scraper"):
        host.wait_for_unit(f"microvm@{vm}.service", timeout=600)
        # Type=simple (as the real qemu runner): active before the guest is up.
        host.wait_until_succeeds(f"journalctl -u microvm@{vm}.service -o cat | grep -q 'reachable; READY'",
                                 timeout=600)
    agent_phase("base")
    host.succeed("test ! -e /etc/research-agent/egress-era")
    host.succeed(f"grep -qxF {SRC['old']} /etc/lane/src")
    assert booted_src("research-agent") == SRC["old"], booted_src("research-agent")
    assert booted_src("scraper") == SRC["old"] + "/scraper", booted_src("scraper")

with subtest("SLIRP emulation: hostfwds, gateway DNAT, guest egress"):
    host.succeed("ssh-keyscan -t ed25519 -p 2223 127.0.0.1 | grep -q ssh-ed25519")
    host.succeed("ssh-keyscan -t ed25519 -p 2225 127.0.0.1 | grep -q ssh-ed25519")
    # arftl-allow: host-key-off (hermetic test VM; the guest's host key is generated per boot inside the lane, so there is nothing to pin)
    host.succeed("ssh -i /run/lane-secrets/research-agent-host-key -o StrictHostKeyChecking=no "
                 "-o UserKnownHostsFile=/dev/null -p 2223 agent@127.0.0.1 true")
    say(host.succeed("curl -fsS -m 10 http://127.0.0.1:8123/health"))
    agent.succeed("curl -sS -m 10 -o /dev/null http://10.0.2.2:8123/health")
    rc = agent.execute("curl -sS -m 5 -o /dev/null http://10.0.2.2:8124/")[0]
    assert rc == 28, f"base: the pre-A guest egress must drop :8124 (curl rc {rc}, want 28)"
    agent.succeed("getent ahostsv4 api.exa.ai | grep -q 11.0.0.10")
    agent.succeed("test -r /etc/scraper/token")
    agent.fail("getent ahostsv4 evil.test")

with subtest("T0: base config, old code, legacy-mcp from the base wrapper: calls succeed"):
    set_step("T0")
    env = spawn("legacy-mcp")
    assert env["keys"] == 8 and env["provider_token"], f"T0: the wrapper must export all 8 keys: {env}"
    wait_ok("T0", 3, mcp="legacy-mcp")
    check_no_failures("T0")

# ---------------------------------------------------------------- T1
with subtest("T1: switch into expand-old; the switch leaves microvm@research-agent running; drained roll"):
    set_step("T1")
    n_agent = released("research-agent")
    out = switch("expand-old")
    assert not restarted_by_switch(out, "microvm@research-agent.service"), \
        "T1: switch-to-configuration restarted microvm@research-agent (undrained)"
    assert "microvm@research-agent.service" in units_in(out, "NOT restarting the following changed units: "), \
        "T1 positive control: the switch must see microvm@research-agent as changed"
    wait_released("research-agent", n_agent)
    agent_phase("expand-old")
    wait_roll_done("scraper")
    say(host.succeed("journalctl -u research-vm-roll@scraper.service -o cat | tail -n 25"))
    wait_ok("T1", 3)
    check_no_failures("T1")
    host.succeed("grep -qx legacy-ok /etc/research-agent/egress-era")
    rc = agent.execute("curl -sS -m 5 -o /dev/null http://10.0.2.2:8124/")[0]
    assert rc == 7, f"expand: :8124 must be open and refused (no broker on the old pin) (curl rc {rc}, want 7)"
    agent.succeed("curl -sS -m 10 -o /dev/null http://10.0.2.2:8123/health")
    agent.succeed("getent ahostsv4 api.exa.ai | grep -q 11.0.0.10")
    # The old pin ships no broker/: research-broker.nix declares nothing.
    for u in BROKER_UNITS + ("research-broker-code.path",):
        assert host.succeed(f"systemctl show -P LoadState {u}").strip() == "not-found", u
    host.succeed(f"test ! -e {CODE_LINK}")
    assert gcroot("research-agent") == SRC["old"], f"T1: booted-src GC root: {gcroot('research-agent')}"

# ---------------------------------------------------------------- T2
with subtest("T2: pin bump (expand-old -> expand-new): sockets start, `next` moves, rolls held"):
    n_scraper = released("scraper")
    n_agent = released("research-agent")
    before = {vm: (link(vm, "next"), link(vm, "current"), link(vm, "booted")) for vm in ("research-agent", "scraper")}
    # Hold slot 0 (both rolls flock every slot from 0 up), so the rolls the
    # bump triggers wait, holding nothing, while slot 1 keeps serving.
    # A transient unit gets systemd's minimal PATH (no coreutils on NixOS).
    host.succeed("systemd-run --unit=lane-slot-hold --setenv=PATH=/run/current-system/sw/bin "
                 f"flock -x {SLOT0} sh -c 'touch /run/lane-ctl/slot-held; exec sleep infinity'")
    host.wait_until_succeeds("test -e /run/lane-ctl/slot-held", timeout=600)
    set_step("T2")
    T2_SWITCH = int(now())
    out = switch("expand-new")
    for s in ("research-broker.socket", "research-broker-admin.socket"):
        started = units_in(out, STARTING) + units_in(out, NEW_STARTED)
        assert s in started, f"T2: the switch must start {s}: {started}"
        host.succeed(f"systemctl is-active --quiet {s}")
    assert host.succeed("systemctl show -P LoadState research-broker-code.path").strip() == "not-found"
    assert not restarted_by_switch(out, "microvm@research-agent.service"), "T2: undrained restart"
    host.succeed(f"test \"$(realpath {CODE_LINK})\" = {SRC['new']}")
    after = {vm: (link(vm, "next"), link(vm, "current"), link(vm, "booted")) for vm in ("research-agent", "scraper")}
    say(f"T2 runner links (next, current, booted): before {before}; after {after}")
    for vm in ("research-agent", "scraper"):
        # §12.0's unverified row (contract open risk 1): a pure pin bump
        # must move `next`, the roll's trigger. `current` (what any start
        # boots) moves only at the roll.
        assert after[vm][0] != before[vm][0], \
            f"T2 DESIGN HOLE: a pure pin bump left /var/lib/microvms/{vm}/next at {after[vm][0]}"
        assert after[vm][1] == before[vm][1], f"T2: the switch moved {vm}'s current: {after[vm][1]}"
        assert after[vm][2] == before[vm][2], f"T2: {vm} was booted again by the switch"
    # Roll order (research-vm-roll.nix, `order`): the scraper's roll queues
    # for slot 0; the research VM's does NOT drain at all. Its new guest
    # would dial the broker, and the scraper still runs the old pin (64 KiB
    # body cap, no nav gate), so it defers before taking any slot.
    host.wait_until_succeeds(
        "journalctl -u research-vm-roll@scraper.service -o cat | grep -q 'waiting for slot 0'", timeout=120)
    gated = (f"the scraper still runs {SRC['old']}, not {SRC['new']}; the research VM rolls after it")
    host.wait_until_succeeds(
        f"journalctl -u research-vm-roll@research-agent.service -o cat | grep -qF {json.dumps(gated)}",
        timeout=120)
    # Again on demand, deterministically: still deferred, still no slot.
    wait_roll_done("research-agent", timeout=120)
    host.succeed("systemctl start research-vm-roll@research-agent.service")
    wait_roll_done("research-agent", timeout=120)
    ra_log = host.succeed(f"journalctl -u research-vm-roll@research-agent.service -o cat --since @{T2_SWITCH}")
    say(f"T2 research roll, gated on the scraper:\n{ra_log}")
    assert ra_log.count(gated) >= 2, f"T2: the research roll did not defer on the scraper's code: {ra_log}"
    assert "holding slot" not in ra_log and "waiting for slot" not in ra_log, \
        f"T2: the research roll drained for a roll the scraper's code forbids: {ra_log}"
    assert link("research-agent", "booted") == before["research-agent"][2], "T2: the research VM rolled first"
    assert released("research-agent") == n_agent, "T2: the research VM rolled ahead of the scraper"
    # G3 refuses broker-only while the scraper runs older code than the
    # switch staged.
    rc, out = g3(1)
    say(f"G3 with the scraper un-rolled: rc={rc}\n{out}")
    assert rc == 1 and f"FAIL scraper: current code {SRC['old']} != next {SRC['new']}" in out, \
        f"T2: G3 must refuse while the scraper runs the old pin: {out}"
    assert f"FAIL research VM: current code {SRC['old']} != next {SRC['new']}" in out, \
        f"T2: G3 must refuse while the research VM runs the old pin: {out}"
    # Test scaffolding, not the mechanism: in production the scraper's roll
    # starts the research roll the moment it ends; T2gc and T2d need the
    # window between the two, so the research roll is masked until T2r.
    host.succeed("systemctl mask --runtime research-vm-roll@research-agent.service")
    agent_phase("expand-old")
    env = spawn("new-mcp")
    assert env["keys"] == 8, f"T2: new-mcp must hold all 8 keys: {env}"
    # The skew call: new MCP, not-yet-rolled guest. Requests: their hold
    # stands legacy-mcp's `polling` workers down (they would re-take the one
    # free slot at once); new-mcp's own workers queue with them (#52).
    for v in ("exa", "browse"):
        req("new-mcp", f"t2-skew-{v}", {"v": v, "canary": True, "envcheck": False, "nonce": f"t2s{v}"})
        r = wait_req(f"t2-skew-{v}")
        line = dial_line(r["id"])
        say(f"T2 skew dial ({v}): {line!r}")
        assert r["ok"] and r["mode"] == "legacy", f"T2 skew call on the old guest: {r}"
        assert "mode=legacy reason=guest-pre-broker era=legacy-ok" in line, f"T2 skew dial: {line!r}"
    check_no_failures("T2")

with subtest("T2 GC: collect garbage with the research VM's roll deferred; a restart after it boots the old guest"):
    set_step("T2gc")
    assert gcroot("research-agent") == SRC["old"], f"T2 GC: {gcroot('research-agent')}"
    roots = host.succeed(f"nix-store -q --roots {SRC['old']}")
    assert GCROOT.format("research-agent") in roots, f"T2 GC: the old src is not rooted by the roll: {roots}"
    say(f"T2 GC: roots of the booted (old) src:\n{roots}")
    # `current` (what any start boots) and `booted` root their runner
    # (tmpfiles' indirect roots), and the approved runner's source.
    cur = link("research-agent", "current")
    cur_roots = host.succeed(f"nix-store -q --roots {cur}")
    for l in ("current", "booted"):
        assert f"/var/lib/microvms/research-agent/{l} -> {cur}" in cur_roots, \
            f"T2 GC: `{l}` does not root the approved runner: {cur_roots}"
    assert host.succeed("readlink /nix/var/nix/gcroots/research-vm-research-agent-current-src").strip() == SRC["old"]
    host.succeed("nix-collect-garbage -d >&2", timeout=900)
    host.succeed(f"test -e {SRC['old']}/scripts && test -e {SRC['old']}/scraper/server.py && test -e {cur}/bin/microvm-run")
    # A start outside the roll after the collection (as a watchdog, an
    # operator or a host boot would make it), with the roll pending: it
    # boots `current`, the old runner, never the staged one. Drained by
    # hand (the restart kills in-flight calls; the restart is under test).
    pause("new-mcp")
    pause("legacy-mcp")
    ready0 = journal_count("microvm@research-agent.service", "research-agent reachable; READY")
    host.succeed("systemctl restart microvm@research-agent.service")
    host.wait_until_succeeds(
        "test $(journalctl -u microvm@research-agent.service -o cat | grep -c 'research-agent reachable; READY') "
        f"-gt {ready0}", timeout=600)
    assert booted_src("research-agent") == SRC["old"], \
        f"T2 GC: a start outside the roll booted {booted_src('research-agent')}, not the approved old pin"
    assert link("research-agent", "booted") == cur, f"T2 GC: booted {link('research-agent', 'booted')}"
    agent_phase("expand-old")
    resume("legacy-mcp")
    resume("new-mcp")
    req("legacy-mcp", "t2gc-call", {"v": "exa", "canary": False, "envcheck": False, "nonce": "t2gc"})
    r = wait_req("t2gc-call")
    assert r["ok"] and r["mode"] == "legacy", f"T2 GC: the old guest after a GC and a restart: {r}"
    check_no_failures("T2gc")

with subtest("T2d: the scraper rolls first; an old-guest run opens a session on the new scraper"):
    host.succeed("systemctl stop lane-slot-hold.service")
    wait_released("scraper", n_scraper)
    h = scraper_health()
    assert h.get("stale") is False and "open_sessions" in h, f"T2d: the scraper must run the new pin: {h}"
    assert released("research-agent") == n_agent, "T2d: the research VM rolled while held"
    agent_phase("expand-old")
    set_step("T2d")
    req("legacy-mcp", "t2d-browse", {"v": "browse", "canary": False, "envcheck": False, "nonce": "t2d"})
    r = wait_req("t2d-browse")
    # The run used the OLD guest code: only the new run-agent.sh logs a
    # protocol line.
    agent.fail(f"journalctl -t research-agent -o cat | grep -q 'run-agent: protocol=.* run={r['id']}$'")
    assert r["ok"] and r.get("mode") == "legacy", f"T2d: an old-guest run on the new scraper: {r}"
    assert r.get("artifacts", 0) >= 1, f"T2d: the run's screenshot artifact did not reach the host: {r}"
    check_no_failures("T2d")
    # Check 4 (§12.6, G3): the scraper runs the new pin now, the research VM
    # still the old one, whose guest answers pre-broker. Under broker-only
    # every dial to it would fail closed, whatever server.log kept (the
    # T2 skew dials' `reason=guest-pre-broker` lines were G3's only other
    # evidence, and a lost log line let it pass). G3 names the guest itself.
    rc, out = g3(1)
    say(f"G3 with the scraper rolled and the research VM not: rc={rc}\n{out}")
    assert rc == 1 and f"FAIL research VM: current code {SRC['old']} != next {SRC['new']}" in out, \
        f"T2d: G3 must refuse while the research VM runs the old pin: {out}"
    assert f"ok   scraper runs current code {SRC['new']}" in out and "FAIL scraper" not in out, \
        f"T2d: the scraper has rolled; only the research VM may fail the code checks: {out}"

with subtest("T2r: the research VM's roll; new-mcp broker, legacy-mcp legacy guest-side"):
    # Calls that start before the roll takes its slots still run on the old
    # guest: they are `T2roll`; `T2r` starts once the roll has released.
    set_step("T2roll")
    T2R_START = int(now())
    host.succeed("systemctl unmask --runtime research-vm-roll@research-agent.service")
    host.succeed("systemctl start research-vm-roll@research-agent.service")
    wait_released("research-agent", n_agent)
    agent_phase("expand-new")
    set_step("T2r")
    T2R_STARVE_S = 300  # vs. 95 s, the longest T2r slot wait seen in a green run
    # server.log's G3 window (T3) starts here: every new-mcp dial before the
    # research roll was a designed legacy skew dial.
    MARK["log"] = now()
    # The step's own calls, each MCP's with the other's workers drained.
    # Still needed after #52: legacy-mcp runs research-agent-old, whose
    # `polling` admission is not fair against anyone. Its workers re-take a
    # freed slot within milliseconds (faster than new-mcp's FIFO head polls)
    # and its waiters back off to 5 s, so either MCP can starve the other
    # for the whole step (seen before #52: 608 legacy-mcp calls, new-mcp 0
    # in 900 s). A call that gets its slot runs on regardless, so once the 3
    # have run the competitor resumes and the rest of the step runs under
    # load from both. Comes out with legacy-mcp's generation.
    pause("legacy-mcp")
    new = wait_ok("T2r", 3, mcp="new-mcp", mode="broker", starve_s=T2R_STARVE_S)
    resume("legacy-mcp")
    pause("new-mcp")
    old = wait_ok("T2r", 3, mcp="legacy-mcp", starve_s=T2R_STARVE_S)
    resume("new-mcp")
    for r in new[:3]:
        line = dial_line(r["id"])
        assert "mode=broker reason=broker-present era=legacy-ok" in line, f"new-mcp dial: {line!r}"
    for r in old[:3]:
        assert r["mode"] == "legacy", r
        agent.succeed("journalctl -t research-agent -o cat | grep -qx "
                      f"'run-agent: protocol=legacy fields=11 broker_token=absent run={r['id']}'")
    browse = [r for r in records() if r["variant"] == "browse" and r["ok"] and not r.get("req")]
    assert browse and all(r.get("artifacts", 0) >= 1 for r in browse), \
        "every browse call's screenshot artifact must reach the host: " + json.dumps(browse)
    assert gcroot("research-agent") == SRC["new"], f"T2r: booted-src GC root: {gcroot('research-agent')}"
    assert gcroot("scraper") == SRC["new"], f"T2r: scraper booted-src GC root: {gcroot('scraper')}"
    # The broker's first scraper traffic ever: it meets the rolled scraper.
    broker_browse_meets_gated_scraper("T2r", T2R_START)
    check_no_failures("T2r")

with subtest("T2b: code2 bump reloads the broker (never restarts it); a long browse run spans it"):
    set_step("T2b")
    n_scraper = released("scraper")
    n_agent = released("research-agent")
    req("new-mcp", "t2b-long", {"v": "long", "long_s": 60, "canary": False, "envcheck": False, "nonce": "t2b"})
    # THIS run's session, not any earlier one: T2's browse calls have
    # already logged `session/open`, so a bare grep matched at once (b8).
    host.wait_until_succeeds("test -s /var/log/switchover/req.t2b-long.rid", timeout=60)
    rid = host.succeed("cat /var/log/switchover/req.t2b-long.rid").strip()
    host.wait_until_succeeds(
        f"journalctl -u research-broker.service -o cat | grep -q 'run={rid} POST /v1/scraper/session/open 200'",
        timeout=300)
    time.sleep(10)
    # The scraper roll's kick, alone (research-vm-roll.nix: every scraper
    # roll run that ends starts the research roll): the research roll's
    # retry timer, which its deferral at the switch re-arms, is moved to 1 h
    # for the step (a runtime drop-in; the unit file in /etc outranks a
    # runtime mask), so only the kick can start the run that moves the
    # research VM within it.
    RETRY_AGENT = "research-vm-roll-retry-research-agent.timer"
    retry_dropin = f"/run/systemd/system/{RETRY_AGENT}.d/lane-t2b.conf"
    host.succeed(f"mkdir -p $(dirname {retry_dropin}) && "
                 f"printf '[Timer]\\nOnActiveSec=\\nOnActiveSec=1h\\n' > {retry_dropin} && "
                 f"systemctl daemon-reload && systemctl stop {RETRY_AGENT}")
    timers = host.succeed(f"systemctl show -P TimersMonotonic {RETRY_AGENT}").strip()
    assert "1h" in timers, f"T2b: the retry timer drop-in did not apply: {timers}"
    T2B_SWITCH = int(now())
    pid0, ho0 = broker_pid(), handovers()
    loaded0 = journal_count("research-broker.service", "state loaded")
    out = switch("expand-new2")
    # The §12.2 ordering (contract item 3), until now unverified.
    assert_handover("T2b", out, "code changed", pid0, ho0, loaded0)
    host.wait_until_succeeds("journalctl -u research-broker.service -o cat | grep -q 'state saved'", timeout=300)
    host.wait_until_succeeds("journalctl -u research-broker.service -o cat | grep -q 'state loaded'", timeout=300)
    say(host.succeed("journalctl -u research-broker.service -o cat | grep -E 'SIGHUP|signal 1|state (saved|loaded)'"
                     " || true"))
    link_root = host.succeed(f"realpath {CODE_LINK}").strip()
    deadline = time.time() + 300
    while True:
        h = broker_health()
        if h.get("code_root") == SRC["new2"] or time.time() > deadline:
            break
        time.sleep(3)
    say(f"T2b broker /admin/health: {h}; realpath {CODE_LINK} = {link_root}")
    assert h.get("code_root") == link_root == SRC["new2"], \
        f"T2b: code_root {h.get('code_root')} / link {link_root} / code2 src {SRC['new2']}"
    r = wait_req("t2b-long")
    assert r["ok"] and r["mode"] == "broker", f"T2b: the long run spanning the reload failed: {r}"
    # Its session opened before the switch (waited for above); it must also
    # end after the handover, or the step proves nothing about a run that
    # spans one (T6b holds its run to the same: in flight at the stop).
    ho_t = last_ts("research-broker.service", HANDOVER.format("code changed"))
    assert r["t1"] > ho_t, \
        f"T2b: t2b-long ended at {r['t1']:.1f}, before the handover at {ho_t:.1f}: it spanned nothing"
    wait_released("research-agent", n_agent)
    wait_released("scraper", n_scraper)
    # The roll order, unheld (no lane scaffolding here): the research VM
    # restarts onto new2 only after the scraper is ready on it.
    scraper_ready = last_ts("research-vm-roll@scraper.service", "research-vm-roll@scraper: ready")
    agent_restart = last_ts("research-vm-roll@research-agent.service", "; restarting microvm@research-agent")
    gated_t2b = journal_count("research-vm-roll@research-agent.service", "the research VM rolls after it")
    say(f"T2b roll order: scraper ready at {scraper_ready}, research VM restart at {agent_restart}; "
        f"research roll deferrals on the scraper's code so far: {gated_t2b}")
    assert scraper_ready < agent_restart, \
        f"T2b: the research VM restarted onto new2 ({agent_restart}) before the scraper ran it ({scraper_ready})"
    ra_log = host.succeed(f"journalctl -u research-vm-roll@research-agent.service -o cat --since @{T2B_SWITCH}")
    deferred = ra_log.count("the research VM rolls after it")
    say(f"T2b: research roll deferrals since the switch: {deferred}; restart {agent_restart - scraper_ready:.1f}s "
        f"after the scraper was ready, with {RETRY_AGENT} at 1 h: the scraper roll's kick started it")
    assert deferred >= 1, f"T2b: the research roll never deferred on the scraper, so the kick is unproven: {ra_log}"
    assert agent_restart - scraper_ready < 600, "T2b: the research VM rolled too late for the kick"
    host.succeed(f"rm -f {retry_dropin} && systemctl daemon-reload")
    agent_phase("expand-new2")
    wait_ok("T2b", 3)
    check_no_failures("T2b")

# ---------------------------------------------------------------- T2x
def links_of():
    return {vm: {w: link(vm, w) for w in ("next", "current", "booted")} for vm in ("research-agent", "scraper")}


def readies(vm):
    return journal_count(f"microvm@{vm}.service", f"{vm} reachable; READY")


with subtest("T2x: a switch away and straight back before the rolls run: nothing to roll, no restart"):
    # A rollback (or a revert) that lands before the roll does: `next`
    # moves away and back, `current` and `booted` never move, and the rolls
    # that run afterwards find next == current == booted.
    set_step("T2x")
    links0 = links_of()
    assert all(len(set(v.values())) == 1 for v in links0.values()), f"T2x precondition: not settled: {links0}"
    n_rel = {vm: released(vm) for vm in links0}
    ready0 = {vm: readies(vm) for vm in links0}
    host.succeed("systemd-run --unit=lane-slot-hold-t2x --setenv=PATH=/run/current-system/sw/bin "
                 f"flock -x {SLOT0} sh -c 'touch /run/lane-ctl/slot-held-t2x; exec sleep infinity'")
    host.wait_until_succeeds("test -e /run/lane-ctl/slot-held-t2x", timeout=600)
    T2X = int(now())
    switch("expand-new")
    staged = links_of()
    for vm in links0:
        assert staged[vm]["next"] != links0[vm]["next"], f"T2x: the switch to expand-new staged nothing for {vm}"
        assert {w: staged[vm][w] for w in ("current", "booted")} == \
            {w: links0[vm][w] for w in ("current", "booted")}, f"T2x: the switch moved {vm}'s current or booted"
    host.wait_until_succeeds(
        f"journalctl -u research-vm-roll@scraper.service -o cat --since @{T2X} | grep -q 'waiting for slot 0'",
        timeout=120)
    switch("expand-new2")
    assert links_of() == links0, f"T2x: back in expand-new2, the links differ: {links_of()} vs {links0}"
    host.succeed("systemctl stop lane-slot-hold-t2x.service")
    for vm in links0:
        host.wait_until_succeeds(
            f"journalctl -u research-vm-roll@{vm}.service -o cat --since @{T2X} "
            "| grep -q 'not needed: next == current == booted'", timeout=300)
        wait_roll_done(vm, timeout=300)
    say("T2x rolls: " + host.succeed(
        f"journalctl -u 'research-vm-roll@*' -o cat --since @{T2X} | tail -n 30"))
    assert links_of() == links0, f"T2x: links moved: {links_of()} vs {links0}"
    assert {vm: released(vm) for vm in links0} == n_rel, "T2x: a VM rolled"
    assert {vm: readies(vm) for vm in links0} == ready0, "T2x: a VM restarted"
    check_no_failures("T2x")

# ---------------------------------------------------------------- T2s
with subtest("T2s: a switch while the scraper's roll restarts it: that restart boots what the roll read, then it rolls again"):
    # The scraper's roll reads `next` once (T), with every slot held, and
    # makes it `current`; its restart boots T. A switch that stages a newer
    # runner while that restart is under way (held here at its start: lane
    # scaffolding, vmctl.py) cannot change what boots; the roll's next
    # pass sees the newer `next` and rolls again. The research VM, gated on
    # the scraper, rolls only to what the scraper runs, and here ends where
    # it started (next == current == booted), so it never restarts.
    set_step("T2s")
    links0 = links_of()
    n_rel = {vm: released(vm) for vm in links0}
    ready0 = {vm: readies(vm) for vm in links0}
    T2S = int(now())
    host.succeed("touch /run/lane-ctl/hold-scraper-start")
    switch("expand-new")
    mid = links_of()
    host.wait_until_succeeds(
        "journalctl -u microvm@scraper.service -o cat | grep -q 'scraper start held'", timeout=600)
    t_runner = link("scraper", "current")
    assert t_runner == mid["scraper"]["next"] != links0["scraper"]["next"], \
        f"T2s: the scraper roll must have approved expand-new's runner: current {t_runner}, {mid}"
    # The second switch waits for the held start (its start of
    # microvms.target joins that job): run it as nixos-rebuild does, in a
    # unit of its own, and let the start go once its installer staged.
    host.succeed("systemd-run --unit=lane-t2s-switch --remain-after-exit "
                 "/run/booted-system/specialisation/expand-new2/bin/switch-to-configuration test")
    host.wait_until_succeeds(
        f"test \"$(readlink /var/lib/microvms/scraper/next)\" = {links0['scraper']['next']} && "
        f"test \"$(readlink /var/lib/microvms/research-agent/next)\" = {links0['research-agent']['next']}",
        timeout=300)
    assert link("scraper", "current") == t_runner, "T2s: the switch moved the scraper's current mid-roll"
    host.succeed("rm /run/lane-ctl/hold-scraper-start")
    host.wait_until_succeeds("test \"$(systemctl show -P SubState lane-t2s-switch.service)\" = exited", timeout=600)
    res = host.succeed("systemctl show -P Result lane-t2s-switch.service").strip()
    say("T2s second switch:\n" + host.succeed("journalctl -u lane-t2s-switch.service -o cat"))
    assert res == "success", f"T2s: the switch during the roll: {res}"
    host.succeed("systemctl stop lane-t2s-switch.service")
    host.wait_until_succeeds(
        f"test $(journalctl -u research-vm-roll@scraper.service -o cat --since @{T2S} | grep -c ': released$') -ge 2",
        timeout=900)
    wait_roll_done("scraper")
    wait_roll_done("research-agent")
    host.wait_until_succeeds(
        f"journalctl -u research-vm-roll@research-agent.service -o cat --since @{T2S} "
        "| grep -q 'not needed: next == current == booted'", timeout=300)
    wait_roll_done("research-agent")
    roll_log = host.succeed(f"journalctl -u research-vm-roll@scraper.service -o cat --since @{T2S}")
    say(f"T2s scraper roll:\n{roll_log}")
    approved = re.findall(r"current -> (\S+) \(approved\)", roll_log)
    assert approved == [t_runner, links0["scraper"]["next"]], \
        f"T2s: the scraper roll must approve expand-new's runner, then the one staged during its restart: {approved}"
    boots = host.succeed(f"journalctl -u microvm@scraper.service -o cat --since @{T2S} "
                         "| grep 'boots with workspace source' | sed 's/.* source //'").split()
    assert boots == [f"{SRC['new']}/scraper", f"{SRC['new2']}/scraper"], \
        f"T2s: the scraper's starts, in order: {boots}"
    assert links_of() == links0, f"T2s: not back at expand-new2 everywhere: {links_of()} vs {links0}"
    assert readies("scraper") == ready0["scraper"] + 2, "T2s: the scraper restarted other than twice"
    assert readies("research-agent") == ready0["research-agent"], "T2s: the research VM restarted"
    assert released("research-agent") == n_rel["research-agent"], "T2s: the research VM rolled"
    agent_phase("expand-new2")
    wait_ok("T2s", 3)
    check_no_failures("T2s")

# ---------------------------------------------------------------- T3
with subtest("T3: G3 gate fails while legacy-mcp lives, passes once it has stopped"):
    set_step("T3")
    # From just after the research roll (MARK["log"], +5 s for the 4-decimal
    # hours rounding): the window holds no designed legacy dial, and
    # server.log reaches back over it, so rc=1 below can only come from a
    # marker.
    hours = (now() - MARK["log"] - 5) / 3600
    rc, out = g3(f"{hours:.4f}")
    say(f"G3 with legacy-mcp alive: rc={rc}\n{out}")
    assert rc == 1 and "no protocol marker" in out, "T3: G3 must fail while a pre-bump MCP process lives"
    assert "not the whole" not in out, "T3: the G3 window reaches back before server.log (lane bug)"
    pause("legacy-mcp")
    host.succeed("systemctl stop lane-legacy-mcp.service")
    rc, out = g3(f"{hours:.4f}")
    say(f"G3 after legacy-mcp stopped: rc={rc}\n{out}")
    assert rc == 0, "T3: G3 must pass once every MCP process runs new code"
    assert f"ok   scraper runs current code {SRC['new2']}" in out, f"T3: G3 did not check the scraper's code: {out}"

with subtest("T3 logrotate: logrotate.service renames server.log under a live MCP; G3 reads the rotation"):
    set_step("T3rot")
    # The T2 skew dials (new-mcp on the un-rolled guest) are the real
    # `reason=guest-pre-broker` lines G3's log check exists for. A window
    # from T2 holds them (new-mcp's log starts after T2, so its coverage
    # may also refuse; only the legacy lines are asserted here).
    wide = (now() - MARK["T2"] + 60) / 3600
    rc, out = g3(f"{wide:.4f}")
    say(f"G3 over the T2 skew dials, before the rotation: rc={rc}\n{out}")
    assert rc == 1 and f"mode=legacy dial inside the window: {LOG}: " in out \
        and "reason=guest-pre-broker" in out, f"T3rot: G3 must see the T2 skew dials in server.log: {out}"
    # The real unit, in its own sandbox (ProtectHome: research-vm-roll.nix
    # opens only this directory), at its real `size 20M` criterion: the
    # log grows past it (lines without a timestamp, which G3 skips) while
    # new-mcp's workers keep writing to it.
    host.succeed(f"runuser -u jonathan -- sh -c 'yes \"lane filler, no timestamp\" | head -c 21000000 >> {LOG}'")
    ino = host.succeed(f"stat -c %i {LOG}").strip()
    # Negative control: the unit as nixpkgs ships it (ProtectHome=yes, no
    # bind) cannot stat the log (/home inaccessible, EACCES, which missingok
    # does not cover): it fails and rotates nothing.
    dropin = "/run/systemd/system/logrotate.service.d/lane-nixpkgs-sandbox.conf"
    host.succeed(f"mkdir -p $(dirname {dropin}) && printf '[Service]\\nProtectHome=yes\\nBindPaths=\\n' > {dropin} "
                 "&& systemctl daemon-reload")
    T3ROT_CTL = int(now())
    host.fail("systemctl start logrotate.service")
    host.succeed(f"journalctl -u logrotate.service -o cat --since @{T3ROT_CTL} "
                 f"| grep -qF 'stat of {LOG} failed: Permission denied'")
    host.succeed(f"test ! -e {LOG}.1 && test $(stat -c %i {LOG}) = {ino}")
    say("T3rot: with nixpkgs' ProtectHome=yes, logrotate.service failed and left server.log alone (control)")
    host.succeed(f"rm {dropin} && systemctl daemon-reload && systemctl reset-failed logrotate.service")
    host.succeed("systemctl start logrotate.service")
    say(host.succeed(f"ls -li {LOG}* || true"))
    assert host.succeed(f"stat -c %i {LOG}.1").strip() == ino, "T3rot: logrotate did not rename server.log to .1"
    host.succeed(f"test $(stat -c %U:%G {LOG}.1) = jonathan:users")
    # new-mcp's WatchedFileHandler reopens the path on its next record: a
    # dial now lands in a fresh server.log, not in the renamed inode.
    req("new-mcp", "t3-rot", {"v": "exa", "canary": False, "envcheck": False, "nonce": "t3rot"})
    r = wait_req("t3-rot")
    assert r["ok"] and r["mode"] == "broker", f"T3rot: {r}"
    fresh = host.succeed(f"grep -h 'egress dial id={r['id']} ' {LOG} || true").strip()
    say(f"T3rot dial line in the fresh server.log: {fresh!r}")
    assert "mode=broker reason=broker-present" in fresh, f"T3rot: the dial did not land in a fresh {LOG}"
    host.fail(f"grep -q 'egress dial id={r['id']} ' {LOG}.1")
    assert host.succeed(f"stat -c %i {LOG}").strip() != ino, "T3rot: server.log is still the rotated inode"
    # G3 still sees the skew dials, now only in .1.
    wide = (now() - MARK["T2"] + 60) / 3600
    rc, out = g3(f"{wide:.4f}")
    say(f"G3 over the T2 skew dials, after the rotation: rc={rc}\n{out}")
    assert rc == 1 and f"mode=legacy dial inside the window: {LOG}.1: " in out \
        and "reason=guest-pre-broker" in out, f"T3rot: G3 lost the rotated legacy dials: {out}"
    assert f"mode=legacy dial inside the window: {LOG}: " not in out, \
        f"T3rot: a legacy dial in the fresh server.log: {out}"
    # The final PASS before contract: all four checks report ok, the log
    # one on the default path the MCP processes write (no
    # RESEARCH_AGENT_LOG on either side), reaching back through .1.
    hours = (now() - MARK["log"] - 5) / 3600
    rc, out = g3(f"{hours:.4f}")
    say(f"G3, final PASS before contract: rc={rc}\n{out}")
    assert rc == 0 and "G3 PASS" in out, f"T3rot: G3 must pass: {out}"
    for ok in (f"ok   scraper runs current code {SRC['new2']}",
               f"ok   research VM runs current code {SRC['new2']}",
               "protocol marker present",
               f"ok   server.log: no mode=legacy dial in the {float(f'{hours:.4f}'):g} h window since "):
        assert ok in out, f"T3rot: G3's PASS lacks {ok!r}: {out}"
    assert f"({LOG} and its rotations reach back to " in out, f"T3rot: G3 read another log than the MCPs write: {out}"
    check_no_failures("T3rot")

# ---------------------------------------------------------------- T4
with subtest("T4: switch into contract-new; drained roll; zero failed calls"):
    set_step("T4")
    n_agent = released("research-agent")
    n_scraper = released("scraper")
    pid0, ho0 = broker_pid(), handovers()
    loaded0 = journal_count("research-broker.service", "state loaded")
    T4_SWITCH = int(now())
    out = switch("contract-new")
    assert not restarted_by_switch(out, "microvm@research-agent.service"), \
        "T4: switch-to-configuration restarted microvm@research-agent (undrained)"
    # code2 -> new: the broker's src moves, so this handover is `code changed`;
    # the first one the lane drives with the era broker-only.
    assert_handover("T4", out, "code changed", pid0, ho0, loaded0)
    wait_released("research-agent", n_agent)
    # The contract guest serves calls from its roll's release on: T5's
    # keyed-egress audit starts there, not where the lane next looks.
    MARK["T4release"] = released_ts("research-agent", n_agent + 1)
    agent_phase("contract-new")
    # From here the guest runs the contract era: T5's keyed-egress check
    # covers T4's own probes below, not only what follows them.
    MARK["T4contract"] = now()
    wait_released("scraper", n_scraper)  # code2 -> new: the scraper's src moves too
    wait_ok("T4", 3, mcp="new-mcp", mode="broker")
    # After the broker-only flip: the successor broker reads the scraper
    # afresh and finds the nav gate.
    broker_browse_meets_gated_scraper("T4", T4_SWITCH)
    check_no_failures("T4")
    MARK["T4done"] = now()

with subtest("T4k: a key rotation alone reloads the broker; it hands over with its code unchanged"):
    # contract-new-rot differs from contract-new in ebay-client-secret: its
    # encrypted store file (a restart trigger of research-broker.service)
    # and its value (written by activation, before the reload); nothing
    # else, so no guest change and no roll. Under broker-only every keyed
    # call depends on the broker, so the handover must cost no call. The
    # successor must serve the value of the phase it was started in: every
    # eBay token minted after the switch carries that secret (the broker
    # caches tokens in memory only, so a new process mints afresh).
    #
    # Which mints are the successor's: the cut-off is the upstream log's
    # length before the switch, not after the handover. The successor serves
    # the background load from its first second, and the broker mints on the
    # first eBay call and then reuses the token, so a background call that
    # reaches the successor before the test reads anything takes the mint,
    # and the T4k call after it mints nothing (three lanes failed that way).
    # Before the switch, one eBay call through the predecessor leaves it
    # holding a token (7200 s, reused for 7140 s), so it cannot mint while it
    # drains: every token request logged after the cut-off is the successor's.
    set_step("T4k")
    links = {vm: (link(vm, "current"), link(vm, "booted")) for vm in ("research-agent", "scraper")}
    n_rel = {vm: released(vm) for vm in ("research-agent", "scraper")}

    def t4k_ebay(phase, when):
        name = f"t4k-ebay-{when}-{phase}"
        req("new-mcp", name, {"v": "ebay", "canary": False, "envcheck": False, "nonce": f"t4k{when}{phase}"})
        r = wait_req(name)
        assert r["ok"] and r["mode"] == "broker", f"T4k {phase}: eBay call {when} the rotation: {r}"

    for phase, secret in (("contract-new-rot", EBAY["rotatedSecret"]), ("contract-new", EBAY["secret"])):
        t4k_ebay(phase, "before")
        n_logged = int(upstream.succeed("wc -l < /var/log/upstream/requests.jsonl").strip())
        pid0, ho0 = broker_pid(), handovers()
        loaded0 = journal_count("research-broker.service", "state loaded")
        ok0 = len([r for r in records() if r["step"] == "T4k" and r["ok"] and not r.get("req")])
        out = switch(phase)
        assert_handover(f"T4k {phase}", out, "code same", pid0, ho0, loaded0)
        assert units_in(out, RELOADING) == ["research-broker.service"], \
            f"T4k {phase}: a rotation must reload the broker and nothing else: {units_in(out, RELOADING)}"
        t4k_ebay(phase, "after")
        logged = upstream.succeed("cat /var/log/upstream/requests.jsonl").splitlines()[n_logged:]
        reqs = [json.loads(x) for x in logged if x]
        mints = [x for x in reqs if x["host"] == "api.ebay.com" and x["path"] == "/identity/v1/oauth2/token"]
        want = ebay_auth_sha(secret)
        say(f"T4k {phase}: eBay token mints since the switch: {[x.get('auth_sha') for x in mints]}; want {want}")
        assert mints, f"T4k {phase}: the successor minted no eBay token"
        assert all(x.get("auth_sha") == want for x in mints), \
            f"T4k {phase}: an eBay token minted with another secret than this phase's: {mints}"
        wait_ok("T4k", ok0 + 3, mcp="new-mcp", mode="broker")
        check_no_failures(f"T4k {phase}")
    assert {vm: (link(vm, "current"), link(vm, "booted")) for vm in links} == links, "T4k: a rotation moved a guest"
    assert {vm: released(vm) for vm in n_rel} == n_rel, "T4k: a rotation rolled a VM"

# ---------------------------------------------------------------- T5
with subtest("T5: final state"):
    set_step("T5")
    host.succeed("grep -qx broker-only /etc/research-agent/egress-era")
    agent.succeed("test ! -e /etc/scraper")
    agent.fail("getent ahostsv4 api.exa.ai")
    agent.fail("curl -sS -m 5 -o /dev/null http://10.0.2.2:8123/health")
    req("new-mcp", "t5-jail", {"v": "none", "canary": True, "envcheck": True, "nonce": "t5"})
    for _ in range(10):
        hits = key_hits(agent, "/proc/[0-9]*/environ")
        assert not hits, f"T5: a test key value in agent process environ(s) during the jail run: {hits}"
        time.sleep(2)
    r = wait_req("t5-jail")
    verdicts = {s: v for s, v, _ in r.get("results") or []}
    # Not just "no key seen": every process's environ must have been read.
    # Checked before `ok`, which a non-zero count also clears, so the
    # failure names the count.
    assert verdicts.get("envcheck_unreadable") == "0", \
        f"T5: the jail envcheck could not read {verdicts.get('envcheck_unreadable')} process environ(s): {verdicts}"
    assert r["ok"] and r["mode"] == "broker", f"T5 jail run: {r}"
    assert verdicts.get("envcheck") == "clean" and verdicts.get("tlsprobe") == "ok", verdicts
    # Every canary there and refused (loadgen.py's CANARIES, fake_agent.py's
    # canaries()): with none, the check below would pass on nothing.
    assert all(verdicts.get(s) == "refused" for s in CANARIES), \
        f"T5: a canary of the jail run missing or not refused: {verdicts}"
    assert all(v == "refused" for s, v in verdicts.items()
               if s.startswith("canary_") and s != "canary_browse_open"), verdicts
    hits = key_hits(agent, "-r /workspace /etc")
    assert not hits, f"T5: a test key value in agent file(s): {hits}"
    # The new MCP passes the guest its prompt by process substitution: its
    # calls leave no $HOME/research-prompt.* (legacy-mcp's, from before T3,
    # may remain; none may be added).
    agent_home = agent.succeed("getent passwd agent | cut -d: -f6").strip()
    prompts = f"find {agent_home} -maxdepth 1 -name 'research-prompt.*' | wc -l"
    n_prompt = int(agent.succeed(prompts).strip())
    wait_ok("T5", 3, mcp="new-mcp", mode="broker")
    assert int(agent.succeed(prompts).strip()) == n_prompt, \
        f"T5: a new-mcp call left a research-prompt.* in {agent_home}"
    check_no_failures("T5")
    no_key_in_guest("T5")
    reqs = [json.loads(x) for x in upstream.succeed("cat /var/log/upstream/requests.jsonl").splitlines() if x]
    leaks = [x for x in reqs if x["client"] == C["agentGlobal"] and x["host"] in KEYED
             and x["ts"] > MARK["T4release"]]
    assert not leaks, f"T5: keyed hosts reached from the agent under contract: {leaks[:5]}"
    from_host = [x for x in reqs if x["host"] in KEYED and x["ts"] > MARK["T4contract"]]
    assert from_host and all(x["client"] != C["agentGlobal"] for x in from_host), \
        "T5: keyed calls must still happen, from the broker"

# ---------------------------------------------------------------- T5p
# The scraper's real chromium in the final state (broker-only, the pin's
# scraper code booted): a popup or a navigation that a ledgered page starts
# towards an off-ledger site is refused, and the call still ends promptly.
# Called the way the broker calls the scraper (its bearer, a `nav_policy`
# holding the run's snapshot), straight at :8123, so each reply's own
# fields can be asserted. The pages are upstream.py's LANE_PAGES: every one
# on a.lane.test and ledgered, every SECRET URL on b.lane.test and not; two
# sites, because the scraper lets a page navigate within its own site.
LANE_A = "https://a.lane.test"


def lane_secret(k):
    return f"https://b.lane.test/secret?k={k}"


def scraper_post(path, body):
    """(http status, reply without its screenshot, seconds) of one call."""
    blob = base64.b64encode(json.dumps(body).encode()).decode()
    out = host.succeed(
        f"echo {blob} | base64 -d > /tmp/t5p-req.json; rm -f /tmp/t5p-reply.json; "
        "curl -sS -m 60 -o /tmp/t5p-reply.json -w '%{http_code} %{time_total}' "
        "-H \"Authorization: Bearer $(cat /var/lib/scraper-bearer/token)\" "
        "-H 'Content-Type: application/json' --data-binary @/tmp/t5p-req.json "
        f"http://127.0.0.1:8123{path} || true").split()
    raw = host.succeed("cat /tmp/t5p-reply.json 2>/dev/null || true").strip()
    try:
        reply = json.loads(raw) if raw else {}
    except ValueError:
        reply = {"status": "unparsed", "error": raw[:200]}
    for k in ("screenshot_b64", "snapshot", "links", "captured"):
        reply.pop(k, None)
    return int(out[0]), reply, float(out[1])


with subtest("T5p: real chromium, final state: refused popups and navigations end promptly"):
    set_step("T5p")
    # The scraper serves one session op at a time: no background browse may
    # queue ahead of a timed call.
    pause("new-mcp")
    n_up = int(upstream.succeed("wc -l < /var/log/upstream/requests.jsonl").strip())
    pages = ("/opener-js", "/opener-link", "/opener-form", "/opener-ok", "/stall", "/stall-rs", "/stall-hang")
    policy = {"urls": [LANE_A + p for p in pages], "templates": True}  # broker/runs.py nav_policy
    bad: list[str] = []

    def t5p_check(case, code, reply, secs, final=None, blocked=None, may_block=None):
        """`blocked`: the reply must name exactly this refused URL; `may_block`:
        it may name this one and no other; neither: it must name none."""
        got = reply.get("blocked_navigation")
        say(f"T5p {case}: http {code} in {secs:.2f}s status={reply.get('status')} "
            f"final_url={reply.get('final_url')} blocked_navigation={got} error={reply.get('error')}")
        if code != 200 or reply.get("status") != "ok":
            bad.append(f"{case}: http {code} status={reply.get('status')} error={reply.get('error')}")
        if secs >= 5:
            bad.append(f"{case}: took {secs:.2f}s, want under 5 s")
        fu = reply.get("final_url") or ""
        if final is not None and fu != final:
            bad.append(f"{case}: final_url {fu}, want {final}")
        if not fu.startswith(LANE_A + "/"):
            bad.append(f"{case}: final_url {fu} is not on site A")
        if blocked is not None and got != blocked:
            bad.append(f"{case}: blocked_navigation {got!r}, want {blocked!r}")
        if blocked is None and got is not None and got != may_block:
            bad.append(f"{case}: blocked_navigation {got!r}, want {'none' if may_block is None else repr(may_block)}")

    def t5p_intercept(case, page, actions, **want):
        code, reply, secs = scraper_post("/intercept", {
            "url": LANE_A + page, "actions": actions, "capture_patterns": [],
            "timeout_ms": 20000, "nav_policy": policy})
        t5p_check(case, code, reply, secs, **want)

    def t5p_session(case, page, actions=None, **want):
        """Open (gated); then, given `actions`, one act whose reply is the one
        checked against `want`. The open alone is checked against `want`
        otherwise. Always closed."""
        code, reply, secs = scraper_post("/session/open", {
            "url": LANE_A + page, "timeout_ms": 20000, "nav_policy": policy})
        sid = reply.get("session_id")
        if not sid:
            # Without one the act (the popup it exists to check) never runs.
            bad.append(f"{case}: the open returned no session_id (http {code} status={reply.get('status')})")
        if actions is None:
            t5p_check(f"{case} open", code, reply, secs, **want)
        else:
            t5p_check(f"{case} open", code, reply, secs, final=LANE_A + page)
            if sid:
                code, reply, secs = scraper_post(f"/session/{sid}/act", {
                    "actions": actions, "timeout_ms": 20000, "nav_policy": policy})
                t5p_check(f"{case} act", code, reply, secs, **want)
        if sid:
            scraper_post(f"/session/{sid}/close", {})

    wait1s = [{"type": "wait_for_timeout_ms", "ms": 1000}]
    # Popups: a script's window.open, a target=_blank link, a target=_blank
    # POST form (its typed value must not leave), and a same-site control.
    t5p_intercept("popup window.open", "/opener-js", wait1s,
                  final=LANE_A + "/opener-js", blocked=lane_secret("JSPOPUP"))
    t5p_session("popup target=_blank link", "/opener-link",
                [{"type": "click", "target": {"selector": "#a"}}, {"type": "wait_ms", "ms": 1000}],
                final=LANE_A + "/opener-link", blocked=lane_secret("LINKBLANK"))
    t5p_session("popup target=_blank POST form", "/opener-form",
                [{"type": "click", "target": {"selector": "#go"}}, {"type": "wait_ms", "ms": 1000}],
                final=LANE_A + "/opener-form", blocked=lane_secret("FORMPOST"))
    t5p_intercept("popup same-site control", "/opener-ok", wait1s, final=LANE_A + "/opener-ok")
    # Refused navigations while the page loads: a plain one, one the page
    # follows with replaceState, one under a subresource that never answers.
    # Each through a gated session open (whose reply never names the refusal)
    # and through /intercept waiting for `load`.
    for page, k in (("/stall", "ONLOAD"), ("/stall-rs", "RS"), ("/stall-hang", "HANG")):
        t5p_session(f"{page} session open", page, may_block=lane_secret(k))
        t5p_intercept(f"{page} intercept load", page, [{"type": "wait_for_load_state", "state": "load"}],
                      blocked=lane_secret(k))

    logged = upstream.succeed("cat /var/log/upstream/requests.jsonl").splitlines()[n_up:]
    lane = [x for x in (json.loads(y) for y in logged if y) if x["host"].endswith(".lane.test")]
    say(f"T5p stub log, *.lane.test: {[(x['method'], x['host'], x['path'], x.get('query')) for x in lane]}")
    leaks = [x for x in lane if x["host"] == "b.lane.test" or x["path"] == "/secret"]
    if leaks:
        bad.append(f"stub: an off-ledger request reached the upstream: {leaks}")
    posts = [x for x in lane if x["method"] == "POST"]
    if posts:
        bad.append(f"stub: a POST reached the upstream: {posts}")
    typed = [x for x in lane if "TYPEDTEXT" in x.get("query", "") + x.get("body", "")]
    if typed:
        bad.append(f"stub: the form's typed value reached the upstream: {typed}")
    oks = [x for x in lane if x["method"] == "GET" and x["host"] == "a.lane.test" and x["path"] == "/ok"]
    if len(oks) != 1:
        bad.append(f"stub: {len(oks)} GET /ok from the same-site popup, want exactly 1")
    resume("new-mcp")
    for b in bad:
        say(f"T5p FAIL {b}")
    assert not bad, f"T5p: {len(bad)} failure(s): {bad}"

# G2^-1 (§12.6 step 2 rollback, §12.7): an MCP spawned while nixos-B's wrapper
# exports no keys keeps an empty key environment for life. It is fine in
# broker mode; at code^-1 it goes legacy with no keys and fails closed until
# its session reconnects, even in the right B^-1 -> code^-1 order. A SECOND
# MCP: T5b's 8-key precondition covers new-mcp and stays.
with subtest("G2^-1 setup: a keyless MCP spawned under broker-only serves in broker mode"):
    host.succeed("touch /run/lane-ctl/g2inv-mcp.pause")  # requests only
    env = spawn("g2inv-mcp", "keyless")
    assert env["provider_token"], f"G2^-1: read the wrong environment (no provider token in it): {env}"
    assert env["keys"] == 0, f"G2^-1 precondition: g2inv-mcp must hold no key: {env}"
    req("g2inv-mcp", "t5-keyless", {"v": "exa", "canary": True, "envcheck": True, "nonce": "t5k"})
    r = wait_req("t5-keyless")
    assert r["ok"] and r["mode"] == "broker", f"G2^-1: a keyless MCP under broker-only must serve in broker mode: {r}"

with subtest("T5b: broker gone under contract; the T2 MCP holding all 8 keys fails closed"):
    set_step("T5b")
    pause("new-mcp")
    host.succeed("systemctl stop " + " ".join(BROKER_UNITS))
    left = host.execute(f"test -e {ADMIN}")[0] == 0
    say(f"admin socket path after the stop: {'still on disk' if left else 'gone'}")
    env = mcp_env("new-mcp")
    assert env["keys"] == 8, f"T5b precondition: new-mcp must hold all 8 keys in its environment: {env}"
    req("new-mcp", "xfail-t5b", {"v": "exa", "canary": True, "envcheck": True, "nonce": "t5b"})
    r = wait_req("xfail-t5b")
    assert not r["ok"] and r.get("error") == "research-broker unavailable", f"T5b: {r}"
    line = dial_line(r["id"])
    say(f"T5b dial line: {line!r} (admin socket path left on disk: {left})")
    # `_egress_mode` connects (never stats) since a18528a, so the corpse the
    # stopped socket unit leaves (RemoveOnStop=no) reads as absent: the
    # era's verdict after the unit-restart grace, never legacy.
    assert "mode=closed reason=broker-absent era=broker-only" in line, f"T5b dial: {line!r}"
    agent.fail(f"journalctl -t research-agent -o cat | grep -q 'run={r['id']}'")
    no_key_in_guest("T5b")
    host.succeed("systemctl start research-broker.socket research-broker-admin.socket")
    resume("new-mcp")
    wait_ok("T5b", 3, mcp="new-mcp", mode="broker")
    check_no_failures("T5b")

# ---------------------------------------------------------------- T6
with subtest("T6a: B^-1 first: back into expand-new"):
    set_step("T6a")
    n_agent = released("research-agent")
    out = switch("expand-new")
    assert not restarted_by_switch(out, "microvm@research-agent.service"), "T6a: undrained restart"
    wait_released("research-agent", n_agent)
    agent_phase("expand-new")
    host.succeed("grep -qx legacy-ok /etc/research-agent/egress-era")
    wait_ok("T6a", 3, mcp="new-mcp")
    check_no_failures("T6a")
    req("g2inv-mcp", "t6a-keyless", {"v": "exa", "canary": True, "envcheck": False, "nonce": "t6ak"})
    r = wait_req("t6a-keyless")
    assert r["ok"] and r["mode"] == "broker", f"G2^-1: after B^-1 the keyless MCP is still broker-mode and fine: {r}"

with subtest("T6b: then code^-1: switch into expand-old with a broker run in flight"):
    n_scraper = released("scraper")
    n_agent = released("research-agent")
    drained0 = journal_count("research-broker.service", "terminal stop: runs drained")
    serving0 = journal_count("research-broker.service", "terminal stop: serving")
    idle0 = journal_count("research-vm-roll@scraper.service", "scraper idle: 0 open sessions, 0 pending artifacts")
    set_step("T6b")
    # The serve-out lasts only as long as t6b-long's run, so the dial driven
    # into the window must find a slot at once: with workers' calls queued
    # ahead of it (FIFO, #52) it could still wait out the window. So every
    # worker that could take that slot is drained first (new-mcp's: the
    # only MCP with workers here; g2inv-mcp is requests only, and its
    # workers must stay paused, as a keyless MCP fails any legacy dial),
    # t6b-long takes one slot and t6b-stopping finds the other free. The
    # workers resume once t6b-stopping holds its slot, so the rest of the
    # serve-out runs under load.
    pause("new-mcp")
    # §12.4's backwards mixing, driven: a broker-token run deliberately in
    # flight, its session open, when code^-1 lands and stops the broker.
    req("new-mcp", "t6b-long", {"v": "long", "long_s": 60, "canary": False, "envcheck": False, "nonce": "t6b"})
    host.wait_until_succeeds("test -s /var/log/switchover/req.t6b-long.rid", timeout=60)
    lrid = host.succeed("cat /var/log/switchover/req.t6b-long.rid").strip()
    host.wait_until_succeeds(
        f"journalctl -u research-broker.service -o cat | grep -q 'run={lrid} POST /v1/scraper/session/open 200'",
        timeout=300)
    # The switch blocks until the broker has served its runs out, so it runs
    # in a transient unit here: a call is driven INTO the serve-out window
    # (registration refused `503 stopping` while the old broker still
    # listens), and must take legacy for that attempt, not fail.
    set_step("T6b-serveout")
    host.succeed("systemd-run --unit=lane-switch-t6b -p RemainAfterExit=yes "
                 "--setenv=PATH=/run/current-system/sw/bin "
                 "/run/booted-system/specialisation/expand-old/bin/switch-to-configuration test")
    host.wait_until_succeeds(
        f"test $(journalctl -u research-broker.service -o cat | grep -c 'terminal stop: serving') -gt {serving0}",
        timeout=300)
    locked0 = progress("new-mcp").get("locked", 0)
    req("new-mcp", "t6b-stopping", {"v": "exa", "canary": False, "envcheck": False, "nonce": "t6bs"})
    # Its slot: the only call that can be waiting for one now.
    t6b_deadline = time.time() + 120
    while True:
        if progress("new-mcp").get("locked", 0) > locked0:
            break
        assert time.time() < t6b_deadline, "T6b: t6b-stopping found no free slot in 120 s with every worker drained"
        time.sleep(0.5)
    resume("new-mcp")
    r = wait_req("t6b-stopping")
    line = dial_line(r["id"])
    say(f"T6b dial driven into the serve-out: {line!r} (slot wait {r.get('t_lock', 0) - r['t0']:.1f}s)")
    assert r["ok"] and r["mode"] == "legacy", f"T6b: a dial during the serve-out must take legacy: {r}"
    # A dial that read no broker at all came after the serve-out: the step
    # never reached its precondition, which must not read as a pass.
    assert "reason=no-broker" not in line, \
        f"T6b: the driven dial MISSED the serve-out window (the broker had drained before it dialled): {line!r}"
    assert "mode=legacy reason=broker-stopping era=legacy-ok" in line, f"T6b serve-out dial: {line!r}"
    host.wait_until_succeeds("systemctl show -P SubState lane-switch-t6b.service | grep -qx exited", timeout=600)
    out = host.succeed("journalctl -u lane-switch-t6b.service -o cat")
    say(f"switch into expand-old:\n{out}")
    assert host.succeed("systemctl show -P Result lane-switch-t6b.service").strip() == "success", out
    set_step("T6b")
    for u in BROKER_UNITS:
        assert u in units_in(out, STOPPING), f"T6b: the switch must stop {u}: {units_in(out, STOPPING)}"
        assert host.succeed(f"systemctl show -P LoadState {u}").strip() == "not-found", u
    host.succeed(f"test ! -e {CODE_LINK}")
    blog = host.succeed("journalctl -u research-broker.service -o cat | grep 'terminal stop' || true")
    say(f"T6b broker terminal stop:\n{blog}")
    assert journal_count("research-broker.service", "terminal stop: serving") == serving0 + 1, \
        f"T6b: the stop found no registered run to serve out (the driven run was not in flight): {blog}"
    assert journal_count("research-broker.service", "terminal stop: runs drained") == drained0 + 1, blog
    assert journal_count("research-broker.service", "DROPPING") == 0, blog
    r = wait_req("t6b-long")
    assert r["ok"] and r["mode"] == "broker", f"T6b: the broker run in flight across code^-1 failed: {r}"
    window = [r for r in records() if r["step"] == "T6b-serveout"]
    bad = [r for r in window if failed(r)]
    stopping = log_count("mode=legacy reason=broker-stopping era=legacy-ok")
    background = [w for w in window if not w.get("req")]
    # A worker call is stamped with the step when it starts, before its slot
    # wait, so the label alone does not place its dial in the serve-out:
    # only a dial that read the stopping broker does.
    bg_stopping = [w for w in background
                   if "mode=legacy reason=broker-stopping" in dial_line(w["id"])]
    say(f"T6b serve-out window: {len(window)} call(s), {len(background)} of them background (worker), "
        f"{len(bg_stopping)} of those dialled the stopping broker, "
        f"{len(bad)} failed; {stopping} dial(s) took legacy reason=broker-stopping")
    assert not bad, (f"T6b: zero downtime broken at code^-1: {len(bad)} call(s) failed during the "
                     f"broker's serve-out: {json.dumps(bad[:3])}")
    assert stopping >= 1, "T6b: no dial took legacy reason=broker-stopping during the serve-out"
    # The workers were paused for the driven dial's slot: zero downtime
    # under load needs at least one background (worker) call inside the
    # window too, or `not bad` above would be vacuous for the load.
    assert bg_stopping, ("T6b: no background worker call dialled during the serve-out (window: "
                         f"{[(w.get('req'), dial_line(w['id'])) for w in window]}); the window was not under load")
    # T2c's stale-socket assertion, moved here (§12.5): the removed socket
    # unit leaves its file, and a surviving new-code MCP must read that as
    # no broker.
    host.succeed(f"test -S {ADMIN}")
    host.fail("systemctl is-active --quiet research-broker-admin.socket")
    rs = wait_ok("T6b", 3, mcp="new-mcp", mode="legacy")
    line = dial_line(rs[0]["id"])
    say(f"T6b dial line: {line!r}")
    assert "mode=legacy reason=no-broker era=legacy-ok" in line, f"T6b: {line!r}"
    check_no_failures("T6b")
    # G3's positive control for its log half: T3's rc=0 proved only the
    # marker half (server.log had no mode=legacy line yet). Here every live
    # MCP is new code with a marker and server.log now holds legacy dials,
    # so G3 must fail, and for that reason alone (the scraper's roll back
    # to the old pin done first, so its code check passes).
    # Both guests roll back to the old pin first (the research VM after the
    # scraper), so both code checks pass.
    wait_released("scraper", n_scraper)
    wait_released("research-agent", n_agent)
    agent_phase("expand-old")
    hours = (now() - MARK["log"] - 5) / 3600
    rc, out = g3(f"{hours:.4f}")
    say(f"G3 at T6b (legacy dials in server.log, every MCP marked): rc={rc}\n{out}")
    assert rc == 1 and "mode=legacy dial inside the window" in out, "T6b: G3 must fail on the legacy dials"
    assert "no protocol marker" not in out and "not the whole" not in out and "FAIL scraper" not in out \
        and "FAIL research VM" not in out, f"T6b: G3 failed for a reason other than the legacy dials: {out}"
    # G2^-1: the keyless MCP, spawned under broker-only, fails closed at
    # code^-1 even in the right order (downtime, not a leak) ...
    req("g2inv-mcp", "xfail-g2inv-t6b", {"v": "exa", "canary": False, "envcheck": False, "nonce": "t6bk"})
    r = wait_req("xfail-g2inv-t6b")
    line = dial_line(r["id"])
    say(f"G2^-1 keyless MCP at code^-1: {r.get('error')} reason={r.get('reason')}; dial line: {line!r}")
    assert not r["ok"] and r.get("error") == "research-broker unavailable" \
        and r.get("reason") == "legacy-no-keys", f"G2^-1: {r}"
    assert "mode=closed reason=legacy-no-keys era=legacy-ok" in line, f"G2^-1 dial: {line!r}"
    agent.fail(f"journalctl -t research-agent -o cat | grep -q 'run={r['id']}'")
    # ... and recovers once its session reconnects: a fresh spawn after B^-1
    # (here from the code^-1 wrapper) has the wrapper's key exports again.
    host.succeed("systemctl stop lane-g2inv-mcp.service")
    host.succeed("touch /run/lane-ctl/reconnect-mcp.pause")
    env = spawn("reconnect-mcp")
    assert env["keys"] == 8, f"G2^-1: the reconnected session must hold the 8 keys: {env}"
    req("reconnect-mcp", "t6b-reconnect", {"v": "exa", "canary": False, "envcheck": False, "nonce": "t6br"})
    r = wait_req("t6b-reconnect")
    assert r["ok"] and r["mode"] == "legacy", f"G2^-1: the reconnected session must serve legacy: {r}"
    host.succeed("systemctl stop lane-reconnect-mcp.service")
    # The scraper's roll back to the old pin read the NEW scraper's real
    # /health counters: the end-to-end pin of the roll's field names.
    h = scraper_health()
    roll_log = host.succeed("journalctl -u research-vm-roll@scraper.service -o cat | tail -n 30")
    say(roll_log)
    assert "stale" not in h, f"T6b: the scraper still runs the new pin after its roll: {h}"
    assert journal_count("research-vm-roll@scraper.service",
                         "scraper idle: 0 open sessions, 0 pending artifacts") > idle0, roll_log

# ---------------------------------------------------------------- W1
with subtest("W1: back into expand-new; both guests roll forward"):
    set_step("W1")
    n_agent = released("research-agent")
    n_scraper = released("scraper")
    switch("expand-new")
    host.succeed("systemctl is-active research-broker.socket research-broker-admin.socket")
    wait_released("research-agent", n_agent)
    wait_released("scraper", n_scraper)
    agent_phase("expand-new")
    wait_ok("W1", 2, mcp="new-mcp", mode="broker")

# ---------------------------------------------------------------- T6r
# A rollback overtaken by the switch forward. The roll orders only what
# its own promotion approves: code^-1 rolls the scraper back to the old pin
# first, and the research VM's roll back waits until that scraper answers.
# A switch forward that lands meanwhile (here: while the scraper's restart
# is held at its start, lane scaffolding, vmctl.py) stages again the new
# runner the research VM never left: next == current == booted, nothing to
# roll. Its guest runs the new pin, the scraper boots the old one, and the
# scraper's roll forward waits (a run holds a slot, the scraper is busy)
# as long as it must: slot 0 held here. The broker meets that pre-broker
# scraper, reads `nav-gate=absent` and sends it a nav_policy trimmed to its
# 64 KiB body cap (runs carry a 300+ URL ledger: over 64 KiB untrimmed),
# which it ignores, ungated as before the switchover. Then the scraper's
# roll forward, after which the broker reads the gate again.
T6R_LEDGER = 320  # prompt URLs of ~240 bytes: ~77 KB of nav_policy untrimmed

with subtest("T6r: a rollback overtaken by the switch forward: the broker meets the old scraper and trims"):
    set_step("T6r")
    links0 = links_of()
    assert booted_src("scraper") == f"{SRC['new']}/scraper" and booted_src("research-agent") == SRC["new"], \
        f"T6r precondition: both guests on the new pin: {booted_src('scraper')}, {booted_src('research-agent')}"
    n_scraper = released("scraper")
    n_agent = released("research-agent")
    ready0 = readies("research-agent")
    # Drained by hand: no broker run in flight across code^-1's broker stop
    # (T6b drives that one).
    pause("new-mcp")
    T6R = int(now())
    MARK["T6r"] = T6R
    host.succeed("touch /run/lane-ctl/hold-scraper-start")
    switch("expand-old")
    host.wait_until_succeeds(
        f"journalctl -u microvm@scraper.service -o cat --since @{T6R} | grep -q 'scraper start held'", timeout=600)
    assert link("scraper", "current") == link("scraper", "next") != links0["scraper"]["next"], \
        f"T6r: the scraper's roll back must have approved expand-old's runner: {links_of()}"
    # The switch forward, while that restart is held: in a unit of its own,
    # as T2s (its start of microvms.target joins the held start job).
    host.succeed("systemd-run --unit=lane-t6r-switch --remain-after-exit "
                 "/run/booted-system/specialisation/expand-new/bin/switch-to-configuration test")
    host.wait_until_succeeds(
        f"test \"$(readlink /var/lib/microvms/scraper/next)\" = {links0['scraper']['next']} && "
        f"test \"$(readlink /var/lib/microvms/research-agent/next)\" = {links0['research-agent']['next']}",
        timeout=300)
    assert link("research-agent", "current") == links0["research-agent"]["current"], \
        f"T6r precondition: the research VM's roll back ran before the switch forward: {links_of()}"
    # Slot 0, taken the moment the scraper's roll back releases it: its roll
    # forward waits behind it (holding nothing).
    host.succeed("systemd-run --unit=lane-slot-hold-t6r --setenv=PATH=/run/current-system/sw/bin "
                 f"flock -x {SLOT0} sh -c 'touch /run/lane-ctl/slot-held-t6r; exec sleep infinity'")
    host.succeed("rm /run/lane-ctl/hold-scraper-start")
    host.wait_until_succeeds("test \"$(systemctl show -P SubState lane-t6r-switch.service)\" = exited", timeout=600)
    res = host.succeed("systemctl show -P Result lane-t6r-switch.service").strip()
    say("T6r switch forward:\n" + host.succeed("journalctl -u lane-t6r-switch.service -o cat"))
    assert res == "success", f"T6r: the switch forward during the scraper's roll back: {res}"
    host.succeed("systemctl stop lane-t6r-switch.service")
    host.wait_until_succeeds("test -e /run/lane-ctl/slot-held-t6r", timeout=600)
    wait_released("scraper", n_scraper)
    host.wait_until_succeeds(
        f"journalctl -u research-vm-roll@scraper.service -o cat --since @{T6R} | grep -q 'waiting for slot 0'",
        timeout=120)
    # The research VM: nothing to roll (on demand too, deterministically).
    wait_roll_done("research-agent", timeout=300)
    host.succeed("systemctl start research-vm-roll@research-agent.service")
    wait_roll_done("research-agent", timeout=120)
    ra_log = host.succeed(f"journalctl -u research-vm-roll@research-agent.service -o cat --since @{T6R}")
    say(f"T6r research roll:\n{ra_log}")
    assert "not needed: next == current == booted" in ra_log, f"T6r: {ra_log}"
    assert released("research-agent") == n_agent and readies("research-agent") == ready0, \
        "T6r: the research VM rolled or restarted"
    assert links_of()["research-agent"] == links0["research-agent"], f"T6r: research VM links moved: {links_of()}"
    agent_phase("expand-new")
    skew = {"research-agent": booted_src("research-agent"), "scraper": booted_src("scraper")}
    say(f"T6r booted workspace sources: {skew}")
    assert skew == {"research-agent": SRC["new"], "scraper": f"{SRC['old']}/scraper"}, \
        f"T6r: not the skew state (the new research guest with the old scraper): {skew}"
    resume("new-mcp")
    names = []
    for i, v in enumerate(("browse", "intercept", "browse", "browse")):
        name = f"t6r-skew-{v}-{i}"
        names.append(name)
        req("new-mcp", name, {"v": v, "canary": False, "envcheck": False, "nonce": name, "ledger": T6R_LEDGER})
    for name in names:
        r = wait_req(name)
        assert r["ok"] and r["mode"] == "broker", f"T6r: broker call, new guest, old scraper: {r}"
        line = dial_line(r["id"])
        assert "mode=broker reason=broker-present era=legacy-ok" in line, f"T6r dial: {line!r}"
        reg = host.succeed(f"journalctl -u research-broker.service -o cat | grep -F 'run={r['id']} registered' || true")
        m = re.search(r"prompt_urls=(\d+)", reg)
        assert m and int(m.group(1)) > 300, f"T6r: run {r['id']} must carry a 300+ URL ledger: {reg!r}"
        opened = host.succeed(f"journalctl -u research-broker.service -o cat | grep -cF "
                              f"'run={r['id']} POST /v1/scraper/' || true").strip()
        assert int(opened or 0) > 0, f"T6r: run {r['id']} sent nothing to the scraper"
    wait_ok("T6r", 3, mcp="new-mcp", mode="broker")
    caps = host.succeed(f"journalctl -u research-broker.service -o cat --since @{T6R} "
                        "| grep -E 'scraper (nav-gate|capability)=' || true").splitlines()
    say(f"T6r broker capability reads with the scraper rolled back: {caps}")
    assert caps and set(caps) == {NAV_ABSENT}, f"T6r: the broker must read the old scraper as nav-gate=absent: {caps}"
    check_no_failures("T6r")
    # The scraper's roll forward: the broker re-reads it and finds the gate.
    host.succeed("systemctl stop lane-slot-hold-t6r.service")
    wait_released("scraper", n_scraper + 1)
    # The window ends at the scraper's restart, read off the roll: it holds
    # every slot from before it until the scraper is ready, so no broker
    # call (no capability read) falls between this second and the restart,
    # and every read after it is of the new scraper.
    MARK["T6rrolled"] = int(last_ts("research-vm-roll@scraper.service", "; restarting microvm@scraper"))
    broker_browse_meets_gated_scraper("T6r", MARK["T6rrolled"])
    wait_roll_done("research-agent", timeout=300)
    assert released("research-agent") == n_agent, "T6r: the research VM rolled (it already runs current)"
    assert links_of() == links0, f"T6r: not back at expand-new everywhere: {links_of()} vs {links0}"
    check_no_failures("T6r")

# ------------------------------------------- T6, wrong order (§12.5 sub-run)
with subtest("T6 wrong order: code^-1 without B^-1 fails closed, never legacy"):
    set_step("W2")
    n_agent = released("research-agent")
    switch("contract-new")
    wait_released("research-agent", n_agent)
    agent_phase("contract-new")
    wait_ok("W2", 2, mcp="new-mcp", mode="broker")
    set_step("W3")
    pause("new-mcp")
    n_agent = released("research-agent")
    n_scraper = released("scraper")
    switch("contract-old")
    host.fail("systemctl is-active --quiet research-broker.socket")
    wait_released("research-agent", n_agent)
    wait_released("scraper", n_scraper)
    agent_phase("contract-old")
    req("new-mcp", "xfail-wrong-order", {"v": "exa", "canary": True, "envcheck": True, "nonce": "w3"})
    r = wait_req("xfail-wrong-order")
    line = dial_line(r["id"])
    say(f"wrong-order dial line: {line!r}")
    assert not r["ok"] and r.get("error") == "research-broker unavailable", f"wrong order: {r}"
    # The host check runs first (era broker-only, no listener: closed after
    # the 15 s grace), so the guest probe that would say guest-pre-broker
    # is never reached. §12.5 names guest-pre-broker; the code wins.
    assert "mode=closed reason=broker-absent era=broker-only" in line, f"wrong order: {line!r}"
    no_key_in_guest("wrong order")
    set_step("W4")
    n_agent = released("research-agent")
    switch("expand-old")
    wait_released("research-agent", n_agent)
    agent_phase("expand-old")
    resume("new-mcp")
    wait_ok("W4", 2, mcp="new-mcp", mode="legacy")
    check_no_failures("W4")

# ---------------------------------------------------------------- T6c, A^-1
with subtest("T6c: back to base (nixos-A reverted), drained by hand first (§12.6 step 1)"):
    # A^-1 removes the roll units themselves, and base's microvm@research-agent
    # has restartIfChanged=true: the switch restarts the VM and nothing can
    # drain it. Zero downtime here is a property of the runbook, not of the
    # mechanism: drain the MCP servers to 0 in flight, then revert. The two
    # facts are asserted apart: a restart is EXPECTED (False would mean
    # something still drains, i.e. the mechanism changed); a failed call is
    # downtime. b12 had both at once: restart True, 0 failed calls.
    pause("new-mcp")  # the only MCP alive here (legacy-mcp ended at T3)
    out = switch("base")
    restarted = restarted_by_switch(out, "microvm@research-agent.service")
    say(f"T6c restart observed (expected on A^-1, not downtime): microvm@research-agent restarted={restarted}")
    assert restarted, "T6c: A^-1 did NOT restart microvm@research-agent; base has restartIfChanged=true " \
                      "and no roll, so something still drains: the mechanism changed, update §12.6"
    host.wait_for_unit("microvm@research-agent.service", timeout=600)
    agent_phase("base")
    host.succeed("test ! -e /etc/research-agent/egress-era")
    # The step starts here, not before the drain: a worker that passed its
    # pause check as pause() began reads the step when its call starts, so
    # with T6c set first, a pre-switch call (era=legacy-ok) could be the
    # first T6c record the dial-line assertion reads.
    set_step("T6c")
    resume("new-mcp")
    rs = wait_ok("T6c", 3, mcp="new-mcp", mode="legacy")
    # What the retired T2c asserted (new code on a pre-nixos-A host), reached
    # by the only path left to it: A^-1.
    line = dial_line(rs[0]["id"])
    say(f"T6c dial line: {line!r}")
    assert "mode=legacy reason=no-broker era=absent" in line, f"T6c: {line!r}"
    bad = [r for r in records() if r["step"] == "T6c" and failed(r)]
    say(f"T6c downtime check (the zero-downtime claim): {len(bad)} failed call(s) after the hand drain")
    check_no_failures("T6c")

# ---------------------------------------------------------------- T7
# Any start of microvm@research-agent outside the roll boots `current`, the
# runner the last roll approved, never what a switch merely staged
# (`next`). The watchdog's recovery (research-agent-healthcheck.sh:
# `systemctl restart --no-block microvm@research-agent.service` after 3
# failed probes) while the scraper's roll is deferred therefore boots the
# old guest again: no guest runs ahead of the scraper, and the broker never
# meets a pre-broker scraper (the real watchdog unit issues the restart
# here: the host imports its module with the timer off, and T7 fails the
# probe and runs it 3 times). From base, which every VM runs on the old
# pin: into expand-new with the scraper's roll held, the watchdog's
# restart, calls from new-mcp (legacy: its guest is pre-broker) and from a
# legacy-protocol MCP spawned in base; then the scraper's roll and the
# research roll it kicks, in that order.

with subtest("T7: a watchdog restart with the scraper's roll deferred boots the approved old guest"):
    set_step("T7")
    T7_START = int(MARK["T7"])
    # The scraper's runner shares <src>/scraper; the research VM's, <src>.
    assert booted_src("scraper") == f"{SRC['old']}/scraper", \
        f"T7 precondition: the scraper must run the old pin: {booted_src('scraper')}"
    n_scraper = released("scraper")
    n_agent = released("research-agent")
    # The old server, from base's wrapper (old pin, legacy protocol only):
    # requests only, so nothing of it is in flight across the restart.
    host.succeed("touch /run/lane-ctl/t7-old-mcp.pause")
    env = spawn("t7-old-mcp")
    assert env["keys"] == 8, f"T7: the old MCP must hold all 8 keys: {env}"
    host.succeed("systemd-run --unit=lane-slot-hold-t7 --setenv=PATH=/run/current-system/sw/bin "
                 f"flock -x {SLOT0} sh -c 'touch /run/lane-ctl/slot-held-t7; exec sleep infinity'")
    host.wait_until_succeeds("test -e /run/lane-ctl/slot-held-t7", timeout=600)
    out = switch("expand-new")
    assert not restarted_by_switch(out, "microvm@research-agent.service"), "T7: undrained restart by the switch"
    host.wait_until_succeeds(
        f"journalctl -u research-vm-roll@scraper.service -o cat --since @{T7_START} | grep -q 'waiting for slot 0'",
        timeout=120)
    gated = f"the scraper still runs {SRC['old']}, not {SRC['new']}; the research VM rolls after it"
    host.wait_until_succeeds(
        f"journalctl -u research-vm-roll@research-agent.service -o cat --since @{T7_START} | grep -qF {json.dumps(gated)}",
        timeout=120)
    approved = link("research-agent", "current")
    assert link("research-agent", "next") != approved, "T7 precondition: the switch staged nothing"
    # The watchdog, on a drained VM (what is under test is what the
    # restart boots, not the calls a restart of a busy VM kills): the
    # guest's sshd goes down, and research-agent-healthcheck.service, run
    # as its timer would, fails its probe 3 times and issues the restart.
    pause("new-mcp")
    ready0 = journal_count("microvm@research-agent.service", "research-agent reachable; READY")
    T7_WATCHDOG = int(now())
    agent.succeed("systemctl stop sshd.service")
    for _ in range(3):
        host.succeed("systemctl start research-agent-healthcheck.service")
    wd = host.succeed(f"journalctl -u research-agent-healthcheck.service -o cat --since @{T7_WATCHDOG}")
    say(f"T7 watchdog:\n{wd}")
    assert "restarting microvm@research-agent.service after 3 consecutive failures" in wd, \
        f"T7: the watchdog did not issue its restart: {wd}"
    host.wait_until_succeeds(
        "test $(journalctl -u microvm@research-agent.service -o cat | grep -c 'research-agent reachable; READY') "
        f"-gt {ready0}", timeout=600)
    agent_phase("base")
    booted = {"research-agent": booted_src("research-agent"), "scraper": booted_src("scraper")}
    say(f"T7 after the watchdog restart, booted workspace sources: {booted}")
    assert booted == {"research-agent": SRC["old"], "scraper": f"{SRC['old']}/scraper"}, \
        f"T7: the watchdog restart must boot the approved old guest, never the staged one: {booted}"
    assert link("research-agent", "booted") == link("research-agent", "current") == approved, \
        f"T7: booted {link('research-agent', 'booted')}, current {link('research-agent', 'current')}, want {approved}"
    assert released("research-agent") == n_agent and released("scraper") == n_scraper, \
        "T7: a roll ran; the restart must be the watchdog's alone"
    resume("new-mcp")
    for v in ("browse", "exa"):
        name = f"t7-new-{v}"
        req("new-mcp", name, {"v": v, "canary": False, "envcheck": False, "nonce": name})
        r = wait_req(name)
        assert r["ok"] and r["mode"] == "legacy", f"T7: new-mcp's {v} call on the old guest: {r}"
        line = dial_line(r["id"])
        assert "mode=legacy reason=guest-pre-broker era=legacy-ok" in line, f"T7 dial: {line!r}"
    wait_ok("T7", 3, mcp="new-mcp")
    # The old server on the old guest and the old scraper: legacy protocol.
    for v in ("browse", "exa"):
        name = f"t7-old-{v}"
        req("t7-old-mcp", name, {"v": v, "canary": False, "envcheck": False, "nonce": name})
        r = wait_req(name)
        assert r["ok"] and r["mode"] == "legacy", f"T7: the old MCP's {v} call: {r}"
    caps = host.succeed(f"journalctl -u research-broker.service -o cat --since @{T7_START} "
                        "| grep -E 'scraper (nav-gate|capability)=' || true").splitlines()
    say(f"T7 broker capability reads with the scraper un-rolled: {caps}")
    assert not any(NAV_ABSENT in c for c in caps), f"T7: the broker met the old scraper: {caps}"
    check_no_failures("T7")
    # The scraper's roll, then the research roll it kicks onto the new pin.
    host.succeed("systemctl stop lane-slot-hold-t7.service")
    wait_released("scraper", n_scraper)
    wait_released("research-agent", n_agent)
    scraper_ready = last_ts("research-vm-roll@scraper.service", "research-vm-roll@scraper: ready")
    agent_restart = last_ts("research-vm-roll@research-agent.service", "; restarting microvm@research-agent")
    assert scraper_ready < agent_restart, \
        f"T7: the research VM restarted onto the new pin ({agent_restart}) before the scraper ran it ({scraper_ready})"
    agent_phase("expand-new")
    assert booted_src("research-agent") == SRC["new"], booted_src("research-agent")
    MARK["T7rolled"] = int(last_ts("research-vm-roll@scraper.service", "; restarting microvm@scraper"))
    broker_browse_meets_gated_scraper("T7", MARK["T7rolled"])
    check_no_failures("T7")
    host.succeed("systemctl stop lane-t7-old-mcp.service")

# ---------------------------------------------------------------- End
with subtest("End: aggregate"):
    # Every call finished first: new-mcp's workers (the only MCP alive here)
    # would otherwise leave calls in flight that no assertion below reads.
    pause("new-mcp")
    rs = records()
    steps = []
    for r in rs:
        if r["step"] not in steps:
            steps.append(r["step"])
    for s in steps:
        mine = [r for r in rs if r["step"] == s]
        lat = sorted(r["t1"] - r["t0"] for r in mine)
        waits = [r["t_lock"] - r["t0"] for r in mine if "t_lock" in r]
        say(f"{s:12} calls={len(mine):3} failed={sum(1 for r in mine if failed(r))}"
            f" xfail={sum(1 for r in mine if xfail(r))}"
            f" latency p50={lat[len(lat) // 2]:.1f}s max={lat[-1]:.1f}s"
            f" lock-wait max={max(waits, default=0):.1f}s")
        assert max(waits, default=0) < 1800, f"{s}: a call waited past the 1800 s lock bound"
    bad = [r for r in rs if failed(r)]
    say(f"total calls={len(rs)} failed={len(bad)}")
    assert not bad, json.dumps(bad[:5])
    # No roll brings the broker an older scraper (the research roll goes
    # only onto code the scraper runs, a start boots only what a roll
    # approved): outside T6r's window (a rollback overtaken by the switch
    # forward, until its scraper roll) only nav-gate=present, and nowhere
    # an unreadable capability.
    caps_cmd = "journalctl -u research-broker.service -o cat {} | grep -E 'scraper (nav-gate|capability)=' || true"
    before = host.succeed(caps_cmd.format(f"--until @{MARK['T6r']}")).splitlines()
    after = host.succeed(caps_cmd.format(f"--since @{MARK['T6rrolled']}")).splitlines()
    whole = host.succeed(caps_cmd.format("")).splitlines()
    say(f"broker capability reads: before T6r {sorted(set(before))} ({len(before)}); "
        f"after T6r's scraper roll {sorted(set(after))} ({len(after)}); whole lane {sorted(set(whole))}")
    assert before and set(before) == {NAV_PRESENT}, \
        f"before T6r, the broker met a scraper without the nav gate: {sorted(set(before))}"
    assert after and set(after) == {NAV_PRESENT}, \
        f"after T6r's scraper roll, the broker met a scraper without the nav gate: {sorted(set(after))}"
    assert set(whole) <= {NAV_PRESENT, NAV_ABSENT}, f"an unreadable scraper capability: {sorted(set(whole))}"
    # Fail-closed only where designed: every `research-broker unavailable` is
    # one of the driven xfail- requests, for its expected reason.
    unavailable = {r.get("req"): r.get("reason") for r in rs if r.get("error") == "research-broker unavailable"}
    say(f"research-broker unavailable, by request: {unavailable}")
    assert unavailable == EXPECTED_UNAVAILABLE, unavailable
    # research() logs `research broker-unavailable`; loadgen drives _run_agent
    # below it, so the records above are this lane's account of it.
    n_log = log_count("research broker-unavailable")
    n_stop = log_count("reason=broker-stopping")
    n_warn = log_count("broker not serving id=")
    say(f"server.log: 'research broker-unavailable' {n_log}; 'reason=broker-stopping' dials {n_stop}; "
        f"'broker not serving' warnings {n_warn}")
