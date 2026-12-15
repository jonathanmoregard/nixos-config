"""vm-egress-switchover load generator: a research-agent MCP process, minus MCP.

Runs INSIDE the real wrapper's process. lane-mcp spawns the current
specialisation's research-agent-mcp wrapper (its exports, its bootstrap's
dumpability and /run/agenix reads, its packaged venv), and the lane's
sitecustomize.py hands the bootstrap's runpy.run_module("mcp_server.server")
to main() here instead, so `mcp_server.server` is that pin's packaged module,
imported as a module, never a copy; G3's research-mcp-protocheck sees the
real bootstrap in argv. main() writes the G3 protocol marker the way
server.main() does when the code has it, and loops N workers, each doing
what research() does for one call:

    report.touch(); with _vm_lock(...): _run_agent(prompt, id, "normal")

so the slot lock, broker registration, the guest probe, the ssh dial, its
retries and the egress-mode choice are all the real code. Not run: the MCP
stdio layer and the injection scanner (it needs external vendors, so every
research() here would end in a scanner reject). Results: one JSON line per
call to /var/log/switchover/<name>.jsonl, closed fields only.

Configuration (environment, set by lane-mcp):
  LANE_LOADGEN   this MCP's name
  LANE_KEYLESS   `keyless`: drop the 8 keyed values the wrapper exported, the
                 stand-in for an MCP spawned while nixos-B's wrapper exports
                 none
Control files (written by the testScript, root-owned, readable by all):
  /run/lane-ctl/step            current timeline step label, stamped per call
  /run/lane-ctl/<name>.pause    present: workers finish their call and idle
  /run/lane-ctl/<name>.req/*    one-shot extra calls: a JSON plan per file;
                                result lines carry `"req": <file name>`
Report: /var/log/switchover/<name>.env.json, which of the 8 keys this process
holds. Read here, not from /proc/<pid>/environ: the bootstrap sets them after
exec in a non-dumpable process, so that file never shows them.
"""
from __future__ import annotations

import argparse
import atexit
import base64
import itertools
import json
import os
import re
import signal
import sys
import threading
import time
import uuid
from pathlib import Path

CTL = Path("/run/lane-ctl")
# The legacy protocol's 8 keys, by the wrapper's variable names.
KEY_VARS = ("EXA_API_KEY", "TAVILY_API_KEY", "EUIPO_CLIENT_ID", "EUIPO_CLIENT_SECRET",
            "EBAY_CLIENT_ID", "EBAY_CLIENT_SECRET", "TRADERA_APP_ID", "TRADERA_APP_KEY")
VARIANTS = ["exa", "ikea", "ebay", "browse", "intercept"]
# The canaries fake_agent.py's canaries() runs for a `canary` plan in broker
# mode, each of which must come back `refused` (canary_browse_open is the
# session they need, not a canary). All must be there: a run that skipped
# them would otherwise pass every "refused" check by having none.
CANARIES = ("canary_render", "canary_goto", "canary_opaque_fill", "canary_template", "canary_exa_query")
RESULT_RE = re.compile(r"^RESULT (\S+) (\S+)(?: (\S+))?$", re.M)
MODE_RE = re.compile(r"^MODE (\S+)$", re.M)


def plan_prompt(plan: dict) -> str:
    blob = base64.urlsafe_b64encode(json.dumps(plan).encode()).decode().rstrip("=")
    # The entry URLs are plain text so the broker ledgers them from the
    # prompt; the plan (canary URLs included) is not URL-shaped.
    # `ledger`: that many more prompt URLs, ~240 bytes each, so the run's
    # nav_policy outgrows a pre-broker scraper's 64 KiB body cap (T7).
    pad = "k" * 200
    extra = "".join(f" https://shop.test/lane-ledger/{i:04d}/{pad}"
                    for i in range(int(plan.get("ledger", 0))))
    return ("Lane research call: compare kettles. Start at https://shop.test/store "
            f"and https://shop.test/spa .{extra} LANEPLAN:{blob}")


def main() -> None:
    args = argparse.Namespace(name=os.environ["LANE_LOADGEN"], workers=2)
    if os.environ.get("LANE_KEYLESS") == "keyless":
        for var in KEY_VARS:
            os.environ.pop(var, None)
    keyed = sorted(v for v in KEY_VARS if os.environ.get(v, "").startswith("LANEKEY-"))
    Path(f"/var/log/switchover/{args.name}.env.json").write_text(json.dumps(
        {"keys": len(keyed), "keyed": keyed,
         "provider_token": bool(os.environ.get("CLAUDE_CODE_OAUTH_TOKEN"))},
        sort_keys=True) + "\n")

    from mcp_server import server  # the packaged module under test
    try:
        from mcp_server import mcp_marker  # new code only (G3 marker)
    except ImportError:
        mcp_marker = None
    if mcp_marker is not None:
        atexit.register(mcp_marker.remove, mcp_marker.write())
    try:
        from mcp_server import artifact_gate
    except ImportError:
        artifact_gate = None
    unavailable = getattr(server, "_BrokerUnavailable", None)
    # Admission generation (research-agent#52). `fifo`: callers queue and
    # are admitted in arrival order. `polling` (research-agent-old): each
    # waiter polls the slots with a backoff growing to 5 s, so it loses to
    # any caller polling faster, and a worker that frees a slot takes it
    # back within milliseconds, while a FIFO head tries the slots every ~2 s.
    fifo = hasattr(server, "_vm_enqueue")
    Path(f"/var/log/switchover/{args.name}.admission").write_text("fifo\n" if fifo else "polling\n")
    # Old code only (research-agent-old, main HEAD before the switch: no
    # `_BrokerUnavailable`): warm the static-secret cache single-threaded.
    # Its `_secrets()` snapshots SECRETS_CACHE and then skips every name
    # cached after the snapshot, so two concurrent FIRST calls race and the
    # loser ships a run with no provider keys (b5: exa "EXA_API_KEY not
    # set"). Fixed in research-agent 35895c6, on the egress branch only
    # (main 2cdb188 still has the race). New code is NOT warmed: a relapse
    # of the race there must fail the step it happens in.
    if unavailable is None and hasattr(server, "_secrets"):
        server._secrets()

    out_path = Path(f"/var/log/switchover/{args.name}.jsonl")
    out_lock = threading.Lock()
    counter = itertools.count()
    inflight = [0]
    inflight_path = Path(f"/var/log/switchover/{args.name}.inflight")
    # Request priority, only where a `polling` (pre-#52) process takes part:
    # its waiters back off to 5 s and its workers re-take a freed slot at
    # once, so a one-off request starved for the whole 900 s against
    # saturating workers (b8 T2b: t2b-long never registered with the broker
    # while 281 broker runs did). While a request waits for its slot it
    # holds a hold file. A `polling` MCP's request holds `hold.all.*`: every
    # MCP's workers start no new call meanwhile. A `fifo` MCP's request
    # holds `hold.polling.*`: only `polling` workers stand down, and the
    # `fifo` ones keep running, since the queue already orders the request
    # among them (#52), so the step runs under load.
    logd = out_path.parent
    hold_scope = "polling" if fifo else "all"

    def publish(path: Path, text: str) -> None:
        # Whole documents only: the testScript reads these files while they
        # change, and write_text's truncate-then-write lets it read an empty
        # or partial one. Callers hold out_lock (one temp file per path).
        tmp = path.with_name(f".{path.name}.tmp")
        tmp.write_text(text)
        os.replace(tmp, path)

    def track(delta: int) -> None:
        with out_lock:
            inflight[0] += delta
            publish(inflight_path, f"{inflight[0]}\n")

    # Call progress, so a step that sees no result can tell "nothing was
    # attempted" (the harness) from "waiting for a slot" (the lock) from
    # "slot held, no result" (the dial) (b12 T2c: 900 s with no way to tell).
    progress = {"attempted": 0, "locked": 0, "finished": 0}
    progress_path = Path(f"/var/log/switchover/{args.name}.progress")

    def bump(key: str) -> None:
        with out_lock:
            progress[key] += 1
            publish(progress_path, json.dumps(progress, sort_keys=True) + "\n")

    def emit(rec: dict) -> None:
        # A call that cannot be recorded ends the process (#444 CnFgz): its
        # record is the testScript's only account of the call, and a worker
        # that lived on would leave the in-flight count (track, after this)
        # off by one, so pause() would wait out its whole timeout on a call
        # that ended. Dead, the MCP's unit fails where the lane can see it.
        try:
            with out_lock, open(out_path, "a", encoding="utf-8") as f:
                f.write(json.dumps(rec, sort_keys=True) + "\n")
        except Exception as e:  # any failure to record is fatal
            print(f"loadgen {args.name}: cannot record call {rec.get('id')} ({type(e).__name__}); exiting",
                  file=sys.stderr, flush=True)
            os._exit(1)

    def step() -> str:
        try:
            return (CTL / "step").read_text().strip()
        except OSError:
            return "?"

    def one_call(worker: int, plan: dict, req: str | None, counted: bool = False) -> None:
        rid = uuid.uuid4().hex
        st = step()
        rec = {"mcp": args.name, "worker": worker, "id": rid, "step": st,
               "variant": plan.get("v"), "req": req, "t0": time.time()}
        report = server.REPORTS_DIR / f"{rid}.md"
        hold = None
        if not counted:
            track(1)
        bump("attempted")
        try:
            # Inside the try: a setup error still emits its record and
            # takes the call out of the in-flight count pause() waits on.
            server.REPORTS_DIR.mkdir(parents=True, exist_ok=True)
            report.touch()
            if req is not None:
                # The run id, so the testScript can follow this run in the
                # broker's log (its `run=` is this id).
                (logd / f"req.{req}.rid").write_text(rid + "\n")
                hold = logd / f"hold.{hold_scope}.{args.name}.{req}"
                hold.touch()
            with server._vm_lock(server._VM_LOCK_WAIT_SECS):
                if hold is not None:
                    hold.unlink(missing_ok=True)
                rec["t_lock"] = time.time()
                bump("locked")
                rc, _out = server._run_agent(plan_prompt(plan), rid, "normal")
            rec["rc"] = rc
            body = report.read_text(encoding="utf-8", errors="replace") if report.exists() else ""
            if "\nDONE" not in body:
                # Free text on purpose: the closed-vocabulary rule governs
                # the product's guard, and this is a test harness writing to
                # a test log, against fake upstreams and test keys, never read
                # by an agent. Do NOT point loadgen at real providers: this
                # tail and `diag_out` below would then carry real error text.
                # Diagnostics for a report that did not arrive: what the
                # host saw, a re-read after the share's attribute timeout,
                # and the tail of the dial's output (run-agent's stderr).
                rec["diag_size"] = report.stat().st_size if report.exists() else -1
                time.sleep(2)
                body = report.read_text(encoding="utf-8", errors="replace") if report.exists() else ""
                rec["diag_size_2s"] = len(body)
                rec["diag_out"] = (_out or "")[-600:]
            m = MODE_RE.search(body)
            rec["mode"] = m.group(1) if m else None
            rec["results"] = [[s, v, d] for s, v, d in RESULT_RE.findall(body)]
            rec["done"] = "\nDONE" in body
            if artifact_gate is not None and plan.get("v") in ("browse", "long", "reopen"):
                rec["artifacts"] = len(artifact_gate.fetch_artifacts(rid))
            want_fail = [r for r in rec["results"] if r[0].startswith("canary_")
                         and r[0] != "canary_browse_open" and r[1] != "refused"]
            if plan.get("canary") and rec["mode"] == "broker":
                seen = {r[0] for r in rec["results"]}
                want_fail += [[s, "missing", ""] for s in CANARIES if s not in seen]
            # A legacy jail carries the 8 keys in its environment by design;
            # only a broker-mode jail must be clean, and must have been able
            # to read every process's environ (`envcheck_unreadable` 0):
            # a check that could not look must not read as "clean".
            envc = ("envcheck", "envcheck_unreadable")
            bad = [r for r in rec["results"] if not r[0].startswith("canary_")
                   and r[1] not in (("0",) if r[0] == "envcheck_unreadable" else ("ok", "clean"))
                   and not (r[0] in envc and rec["mode"] == "legacy")]
            rec["ok"] = rc == 0 and rec["done"] and not bad and not want_fail
            if not rec["ok"]:
                rec["diag_out"] = (_out or "")[-1200:]
        except Exception as e:  # closed: the class, and the broker's reason code
            rec["ok"] = False
            rec["error"] = type(e).__name__
            if unavailable is not None and isinstance(e, unavailable):
                rec["error"] = "research-broker unavailable"
                rec["reason"] = str(e)[:40]
        finally:
            try:
                if hold is not None:
                    hold.unlink(missing_ok=True)
                report.unlink(missing_ok=True)
            except OSError as e:
                # Recorded, not raised: the call is still emitted and taken
                # out of the in-flight count pause() waits on, and the
                # worker lives on.
                rec["cleanup_error"] = type(e).__name__
            finally:
                rec["t1"] = time.time()
                emit(rec)
                track(-1)
                bump("finished")

    def held() -> bool:
        # Holds (see the request priority above, and the testScript's
        # pause()): a `polling` worker stands down for any hold, a
        # `fifo` worker only for `hold.all.*` (a `polling` caller waiting).
        return (CTL / f"{args.name}.pause").exists() or any(logd.glob("hold.*" if not fifo else "hold.all.*"))

    def worker(i: int) -> None:
        while True:
            if held():
                time.sleep(0.5)
                continue
            # Counted in flight BEFORE the check that lets the call start:
            # pause() touches the pause file and then waits for 0 in flight,
            # so a worker that passes this check is already counted, and one
            # that is not sees the pause and stands down.
            track(1)
            if held():
                track(-1)
                time.sleep(0.5)
                continue
            n = next(counter)
            plan = {"v": VARIANTS[n % len(VARIANTS)], "canary": True,
                    "envcheck": n % 4 == 0, "nonce": uuid.uuid4().hex[:8]}
            one_call(i, plan, None, counted=True)

    def requests() -> None:
        d = CTL / f"{args.name}.req"
        seen: set[str] = set()
        while True:
            try:
                names = sorted(os.listdir(d))
            except OSError:
                names = []
            for n in names:
                if n in seen or n.startswith("."):
                    continue
                seen.add(n)
                try:
                    plan = json.loads((d / n).read_text())
                except (OSError, ValueError):
                    continue
                threading.Thread(target=one_call, args=(-1, plan, n), daemon=True).start()
            time.sleep(0.5)

    # SIGTERM (systemctl stop = the session ending) runs atexit, so the G3
    # marker goes away like the real server's on a clean exit.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    track(0)
    threading.Thread(target=requests, daemon=True).start()
    threads = [threading.Thread(target=worker, args=(i,), daemon=True) for i in range(args.workers)]
    for t in threads:
        t.start()
    while True:
        time.sleep(3600)


if __name__ == "__main__":
    main()
