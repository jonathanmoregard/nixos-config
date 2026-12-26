"""One research call through the packaged MCP server (vm-research-egress).

Runs inside the real wrapper's process (see sitecustomize.py), so
`mcp_server.server` is the pin's packaged module in the environment the
wrapper built. main() does what research() does for one call, minus the MCP
stdio layer and the injection scanner (which needs external vendors):

    report.touch(); with _vm_lock(...): _run_agent(prompt, id, "normal")

The guest's fake_agent.py ignores the prompt; its one URL is there so the
broker pre-ledgers it. LANE_CALL names the call. Writes
/var/log/lane/<name>.json: closed fields, plus a tail of the dial's output
when no report arrived. Test keys and fake upstreams only.
"""
from __future__ import annotations

import json
import os
import re
import time
import uuid
from pathlib import Path

# Third-party key variables the MCP process is checked for.
KEY_VARS = ("EXA_API_KEY", "TAVILY_API_KEY", "EUIPO_CLIENT_ID", "EUIPO_CLIENT_SECRET",
            "EBAY_CLIENT_ID", "EBAY_CLIENT_SECRET", "TRADERA_APP_ID", "TRADERA_APP_KEY")
RESULT_RE = re.compile(r"^RESULT (\S+) (\S+)(?: (\S+))?$", re.M)
MODE_RE = re.compile(r"^MODE (\S+)$", re.M)


PROMPT = "Lane research call: compare kettles. Start at https://shop.test/store ."


def main() -> None:
    name = os.environ["LANE_CALL"]
    out = Path(f"/var/log/lane/{name}.json")
    rid = uuid.uuid4().hex
    rec: dict = {"name": name, "id": rid, "t0": time.time(),
                 "mcp_keys": sorted(v for v in KEY_VARS if os.environ.get(v))}
    from mcp_server import server  # the packaged module under test

    report = server.REPORTS_DIR / f"{rid}.md"
    try:
        server.REPORTS_DIR.mkdir(parents=True, exist_ok=True)
        report.touch()
        with server._vm_lock(server._VM_LOCK_WAIT_SECS):
            rc, dial_out = server._run_agent(PROMPT, rid, "normal")
        rec["rc"] = rc
        body = report.read_text(encoding="utf-8", errors="replace") if report.exists() else ""
        m = MODE_RE.search(body)
        rec["mode"] = m.group(1) if m else None
        rec["results"] = [[s, v, d] for s, v, d in RESULT_RE.findall(body)]
        rec["done"] = "\nDONE" in body
        if not rec["done"]:
            rec["diag_out"] = (dial_out or "")[-1200:]
    except Exception as e:  # the class, and the server's reason
        rec["done"] = False
        rec["error"] = type(e).__name__
        rec["reason"] = str(e)[:80]
    finally:
        report.unlink(missing_ok=True)
        rec["t1"] = time.time()
        tmp = out.with_name(f".{out.name}.tmp")
        tmp.write_text(json.dumps(rec, sort_keys=True) + "\n")
        os.replace(tmp, out)
