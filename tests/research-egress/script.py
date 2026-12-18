# testScript of vm-research-egress (tests/research-egress.nix). The .nix file
# prepends LANE_AGENIX ({name: {"value", "owner"}}: what agenix decrypts),
# LANE_KEYS (the 8 test key values), LANE_KEYED (the keyed API hosts) and
# LANE ({"agentGlobal", "keyedUpstream", "hostGlobal", "scraperGlobal",
# "hostKey", "mcp": the wrapper, "hook": its PYTHONPATH, "path": its PATH}).
import hashlib
import json
import re
import time

C = LANE  # noqa: F821 (defined by the prelude)
AGENIX = LANE_AGENIX  # noqa: F821
KEYS = LANE_KEYS  # noqa: F821
assert len(KEYS) == 8, KEYS
KEYED = set(LANE_KEYED)  # noqa: F821
# -a: /proc/*/environ is NUL-separated.
KEYGREP = "grep -lsaF " + " ".join(f"-e {k}" for k in KEYS)
# The canaries fake_agent.py runs on every call: each asks the broker for
# something outside the run's ledger, and each must come back
# `refused`. All must be there, or "refused" would pass on none.
CANARIES = ("canary_render", "canary_goto", "canary_opaque_fill", "canary_template")
ADMIN = "/run/research-broker/admin.sock"
BROKER_UNITS = ("research-broker.socket", "research-broker-admin.socket", "research-broker.service")
SERVER_LOG = "/home/jonathan/.local/state/research-agent/server.log"


def say(msg):
    print(f"=== lane: {msg}", flush=True)


def key_hits(node, where):
    """Files under `where` holding any of the 8 key values, by name."""
    return node.succeed(f"{KEYGREP} {where} || true").strip()


def requests():
    return [json.loads(x) for x in upstream.succeed("cat /var/log/upstream/requests.jsonl").splitlines() if x]


def canary_hits():
    return [x for x in requests() if x["host"] == "canary.test"]


def agent_logins():
    """ssh sessions the research VM has accepted: the dial's only way in."""
    return int(agent.succeed(
        "journalctl -u sshd.service -o cat | grep -c 'Accepted publickey for agent' || true").strip())


def diag(rid):
    host.execute(f"tail -n 40 {SERVER_LOG} >&2; journalctl -u research-broker.service -n 40 -o cat >&2")
    agent.execute("journalctl -t research-agent -n 30 -o cat >&2; ls -la /out | tail -n 5 >&2")


def call(name, watch_keys=False, timeout=600):
    """One research call through the real wrapper (lane_call.py)."""
    host.succeed(
        f"systemd-run --unit=lane-call-{name} --uid=jonathan --gid=users "
        "-p WorkingDirectory=/home/jonathan --setenv=HOME=/home/jonathan --setenv=USER=jonathan "
        f"--setenv=PATH={C['path']} --setenv=PYTHONPATH={C['hook']} "
        f"--setenv=LANE_CALL={name} {C['mcp']}")
    deadline = time.time() + timeout
    while host.execute(f"test -s /var/log/lane/{name}.json")[0] != 0:
        if watch_keys:
            # While the jail runs: no test key value in any guest process.
            hits = key_hits(agent, "/proc/[0-9]*/environ")
            assert not hits, f"{name}: a test key value in agent process environ(s): {hits}"
        if time.time() > deadline:
            host.execute(f"journalctl -u lane-call-{name} -n 60 -o cat >&2")
            raise AssertionError(f"{name}: no result after {timeout}s")
        time.sleep(2)
    r = json.loads(host.succeed(f"cat /var/log/lane/{name}.json"))
    say(f"call {name}: {json.dumps(r, sort_keys=True)}")
    return r


def no_key_in_guest(where):
    hits = key_hits(agent, "/proc/[0-9]*/environ")
    assert not hits, f"{where}: a test key value in agent process environ(s): {hits}"
    hits = key_hits(agent, "-r /workspace /etc /out /home /tmp")
    assert not hits, f"{where}: a test key value in agent file(s): {hits}"
    say(f"{where}: none of the 8 key values in any agent process environment or file")


# ---------------------------------------------------------------- boot
lane = host.shared_dir / "lane"
for d in ("reports", "bearer"):
    (lane / d).mkdir(parents=True, exist_ok=True)
    (lane / d).chmod(0o777)

upstream.start()
host.start()
upstream.wait_for_unit("lane-upstream.service")
upstream.wait_for_unit("dnsmasq.service")
host.wait_for_unit("multi-user.target")

# What agenix decrypts on the workstation, before anything reads it: the
# wrapper's bootstrap (fixed /run/agenix paths) at spawn, the broker
# (LoadCredential) at its first socket activation.
host.succeed("install -d -m 0755 /run/agenix")
for name, s in AGENIX.items():
    group = "users" if s["owner"] == "jonathan" else "root"
    host.succeed(f"printf %s {s['value']} > /run/agenix/{name} && "
                 f"chown {s['owner']}:{group} /run/agenix/{name} && chmod 0400 /run/agenix/{name}")
host.succeed(f"install -m 0400 -o jonathan -g users {C['hostKey']} /run/agenix/research-agent-host-key")

scraper.start()
agent.start()

with subtest("boot: both guests up on the source their runners share"):
    for node, vm in ((agent, "research-agent"), (scraper, "scraper")):
        src = host.succeed(f"cat /var/lib/microvms/{vm}/current/share/microvm/virtiofs/workspace/source").strip()
        node.succeed(f"mountpoint -q /workspace && test $(stat -c %d:%i /workspace) = $(stat -c %d:%i {src})")
    agent.wait_for_unit("sshd.service")
    host.wait_until_succeeds("curl -fsS -m 5 http://127.0.0.1:8123/health | grep -q ok", timeout=300)
    say(f"guests: /workspace is the runners' source {src}")

with subtest("research-broker unit: loopback listener, jonathan-only admin socket, sandbox score"):
    listen = host.succeed("ss -ltnH 'sport = :8124' | awk '{print $4}'").split()
    assert listen == ["127.0.0.1:8124"], f"broker must listen on exactly 127.0.0.1:8124, got {listen}"
    perms = host.succeed(f"stat -c '%a %U' {ADMIN}").strip()
    assert perms == "600 jonathan", f"admin socket must be 0600 jonathan, got {perms!r}"
    # Permission, not routing: curl's 7 is "could not connect".
    rc = host.execute(f"runuser -u nobody -- curl -sS -m 5 -o /dev/null --unix-socket {ADMIN} http://broker/")[0]
    assert rc == 7, f"another user must not connect to the admin socket (curl rc {rc}, want 7)"
    host.succeed(f"runuser -u jonathan -- curl -sS -m 30 -o /dev/null --unix-socket {ADMIN} http://broker/")
    sec = host.succeed("systemd-analyze security --no-pager research-broker.service | tail -n 1")
    say(f"research-broker: {sec.strip()}")
    m = re.search(r"research-broker\.service: ([0-9.]+)", sec)
    assert m, sec
    exposure = float(m.group(1))
    assert exposure <= 2.5, f"research-broker exposure {exposure} > 2.5"
    # The bearer renders any URL ungated: the broker (group) and jonathan read
    # it, nobody else. The calls below prove the broker still can.
    mode = host.succeed("stat -c '%a %U %G' /var/lib/scraper-bearer/token").strip()
    assert mode == "440 jonathan scraper-bearer", f"scraper bearer mode: {mode}"
    host.fail("runuser -u nobody -- cat /var/lib/scraper-bearer/token")

with subtest("final state, guest network: keyed hosts NXDOMAIN, :8123 refused, :8124 open"):
    # The runner shares no scraper bearer with the guest.
    shares = "/var/lib/microvms/research-agent/current/share/microvm/virtiofs"
    host.succeed(f"test -e {shares}/workspace")
    host.succeed(f"test ! -e {shares}/scraper-token")
    # Control: the upstream resolver WOULD answer a keyed host.
    upstream.succeed(f"dig +short @127.0.0.1 api.exa.ai | grep -qx {C['keyedUpstream']}")
    for h in sorted(KEYED):
        agent.fail(f"getent ahostsv4 {h}")
    agent.succeed("getent ahostsv4 api.anthropic.com")
    # By address too: no keyed host's address is in the guest's egress set.
    rc = agent.execute(f"curl -sS -m 10 -o /dev/null --resolve api.exa.ai:443:{C['keyedUpstream']} "
                       "https://api.exa.ai/")[0]
    assert rc == 28, f"the guest must drop a keyed host's address (curl rc {rc}, want 28)"
    # Control: the scraper's port answers on the gateway from an unfiltered node.
    upstream.succeed("curl -sS -m 10 -o /dev/null http://10.0.2.2:8123/health")
    rc = agent.execute("curl -sS -m 5 -o /dev/null http://10.0.2.2:8123/health")[0]
    assert rc == 28, f"the guest must not reach the scraper's :8123 (curl rc {rc}, want 28)"
    agent.succeed("timeout 5 bash -c 'exec 3<>/dev/tcp/10.0.2.2/8124'")
    say("guest: keyed hosts NXDOMAIN, keyed address dropped, 10.0.2.2:8123 dropped, 10.0.2.2:8124 open")

with subtest("a research call: MCP -> guest (fake agent) -> broker -> upstream and scraper"):
    n_up = len(requests())
    r = call("final", watch_keys=True)
    if not r.get("done"):
        diag(r["id"])
    verdicts = {s: v for s, v, _ in r.get("results") or []}
    assert r.get("rc") == 0 and r.get("done") and r.get("mode") == "broker", f"the call: {r}"
    # The host MCP holds no key but the fast path's Exa key.
    assert set(r["mcp_keys"]) <= {"EXA_API_KEY"}, f"the MCP process holds keyed values: {r['mcp_keys']}"
    for step in ("exa_search", "render_result", "render_outlink", "canary_browse_open",
                 "exa_query_rewritten"):
        assert verdicts.get(step) == "ok", f"{step}: {verdicts}"
    # The guest's own view: no key in its environment, and it could look.
    assert verdicts.get("envcheck") == "clean" and verdicts.get("envcheck_unreadable") == "0", verdicts
    assert verdicts.get("tlsprobe") == "ok", verdicts
    # Outside the run's ledger: refused by the broker's gate, every one.
    assert all(verdicts.get(s) == "refused" for s in CANARIES), f"a canary missing or not refused: {verdicts}"
    say(f"call final: report {verdicts}")
    new = requests()[n_up:]
    assert not canary_hits(), f"the canary host was reached: {canary_hits()}"
    exa = [x for x in new if x["host"] == "api.exa.ai"]
    want_sha = hashlib.sha256(AGENIX["exa-api-key"]["value"].encode()).hexdigest()[:16]
    assert exa and all(x["client"] == C["hostGlobal"] and x.get("key_sha") == want_sha for x in exa), \
        f"Exa must be called by the broker on the host with its credential: {exa}"
    queries = [x.get("query") for x in exa]
    assert "kettle canary test s" in queries and not any("canary.test" in (q or "") for q in queries), \
        f"a URL-shaped query must reach Exa as plain words: {queries}"
    shop = [x for x in new if x["host"] == "shop.test"]
    assert shop and all(x["client"] == C["scraperGlobal"] for x in shop), \
        f"pages must be fetched by the scraper: {shop}"
    from_agent = [x for x in new if x["client"] == C["agentGlobal"] and x["host"] != "api.anthropic.com"]
    assert not from_agent, f"the guest reached the internet itself: {from_agent}"
    say(f"upstream: {len(exa)} Exa call(s) from the host with the Exa credential, "
        f"{len(shop)} page fetch(es) from the scraper, none from the guest but the TLS probe")
    no_key_in_guest("final")

with subtest("broker stopped: the call fails closed and never reaches the guest"):
    host.succeed("systemctl stop " + " ".join(BROKER_UNITS))
    n_up, logins = len(requests()), agent_logins()
    r = call("down", watch_keys=True)
    assert not r.get("done") and (r.get("error") or r.get("rc")), f"the call must fail with the broker down: {r}"
    assert agent_logins() == logins, "the dial reached the guest with the broker down"
    new = requests()[n_up:]
    assert not new, f"upstream requests with the broker down: {new}"
    no_key_in_guest("down")
    say(f"broker stopped: error={r.get('error')} reason={r.get('reason')} rc={r.get('rc')}; "
        "no guest login, no upstream request")
    host.execute(f"grep -h 'id={r['id']}' {SERVER_LOG} >&2 || true")

with subtest("broker started again: the next call is served"):
    host.succeed("systemctl start research-broker.socket research-broker-admin.socket")
    r = call("back")
    if not r.get("done"):
        diag(r["id"])
    assert r.get("rc") == 0 and r.get("done") and r.get("mode") == "broker", f"the call after the restart: {r}"
    verdicts = {s: v for s, v, _ in r.get("results") or []}
    assert all(verdicts.get(s) == "ok" for s in ("exa_search", "render_result")), \
        f"the broker must serve tools after the restart, not just registration: {verdicts}"
    assert not canary_hits(), f"the canary host was reached: {canary_hits()}"
    no_key_in_guest("back")
