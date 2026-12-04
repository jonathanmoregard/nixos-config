#!/usr/bin/env python3
"""coderabbit-broker: one MCP tool that asks CodeRabbit to review a PR's head.

Agents never hold the CodeRabbit API key. This stdio MCP server, started by
Claude Code from the Nix store, reads the agenix secret itself and exposes
exactly one verb, `request_review(repo, pr)`, which calls CodeRabbit's REST
operation "request a review of the current pull-request head"
(POST /v1/repositories/{repository_id}/pull-requests/{n}/review,
docs.coderabbit.ai/api/reference/request-pull-request-review).

Gates, all in this code and all checked before the review request is sent:
  * the repository is OWNER/<name>; anything else is refused;
  * the PR is open (CodeRabbit's own `pull_request.state`);
  * at most RATE_MAX tool calls per RATE_WINDOW_SEC across every broker
    process on this host, counted under a lock in a state file. A call spends
    two requests of CodeRabbit's per-organization "pull requests and reviews"
    budget (10/min: the PR read and the review request) and one or more of the
    separate "list repositories" budget; an unreadable state file refuses;
  * at most one accepted request per PR head: a second nudge on the same
    commit is refused until a new commit lands.

The reply is CodeRabbit's HTTP status, error code and message, nothing else.
The key is read per call, must be one printable token, is sent only in the
request header to API_HOST, and is scrubbed from every string the broker
returns.

The host, key path and owner are constants. The HTTP client ignores proxy
variables, follows no redirect, and trusts only the CA bundle named by argv
(a Nix store path the managed MCP allowlist pins), not SSL_CERT_FILE/_DIR.
Run it with `python3 -I` so PYTHON* variables and user site-packages cannot
load code into the process that reads the key.

Protocol: MCP 2024-11-05 over stdio, JSON-RPC 2.0 line-delimited.
"""
from __future__ import annotations

import fcntl
import http.client
import json
import os
import pwd
import re
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable
from pathlib import Path
from typing import IO, Any

API_HOST = "https://api.coderabbit.ai"
KEY_FILE = Path("/run/agenix/coderabbit-api-key")
OWNER = "jonathanmoregard"
RATE_MAX = 3
RATE_WINDOW_SEC = 60
HTTP_TIMEOUT_SEC = 30
MAX_RESPONSE_BYTES = 1024 * 1024
MAX_REPO_PAGES = 10
MAX_MESSAGE_CHARS = 500
MAX_PR = 2**31 - 1
# One deadline per tool call covers waiting for another broker's lock and
# every HTTP request, so a call always answers inside the 180 s MCP timeout.
CALL_BUDGET_SEC = 150
LOCK_POLL_SEC = 0.05

_NAME_RE = re.compile(r"[A-Za-z0-9._-]{1,100}")
_ID_RE = re.compile(r"[1-9][0-9]{0,19}")
_SHA_RE = re.compile(r"[0-9a-f]{40}")
_CONTROL_RE = re.compile(r"[\x00-\x08\x0b-\x1f\x7f]")
_KEY_RE = re.compile(r"[\x21-\x7e]{8,512}")


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """A 3xx is returned to the caller as an HTTPError; the key never follows it."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):  # noqa: ANN001
        return None

TOOL = {
    "name": "request_review",
    "description": (
        "Ask CodeRabbit to review the current head of an open pull request in "
        f"{OWNER}/*. Use it once per head, when CodeRabbit has not reviewed the "
        "head (paused, skipped or stale). Refused for other owners, closed or "
        "merged PRs, a head already requested, or more than "
        f"{RATE_MAX} requests per {RATE_WINDOW_SEC}s. A 202 means CodeRabbit "
        "accepted the request, not that a review ran; watch the PR for it."
    ),
    "inputSchema": {
        "type": "object",
        "properties": {
            "repo": {"type": "string", "description": f"{OWNER}/<name>"},
            "pr": {"type": "integer", "minimum": 1, "maximum": MAX_PR},
        },
        "required": ["repo", "pr"],
        "additionalProperties": False,
    },
}
SERVER_INFO = {"name": "coderabbit-broker", "version": "1.0.0"}


class Refused(Exception):
    """A gate said no; nothing was sent to CodeRabbit's review endpoint."""


class Broker:
    def __init__(self, api_host: str, key_file: Path, state_dir: Path, cafile: Path,
                 clock: Callable[[], float] = time.time) -> None:
        self.api_host = api_host
        self.cafile = cafile
        # Every key this process has sent: the file can rotate mid-call.
        self._sent_keys: set[str] = set()
        self._deadline = 0.0  # time.monotonic() by which the current call answers
        self.key_file = key_file
        self.state_dir = state_dir
        self.clock = clock

    # ---- gates -------------------------------------------------------------

    @staticmethod
    def validate(arguments: object) -> tuple[str, int]:
        if not isinstance(arguments, dict):
            raise Refused("arguments must be an object with repo and pr")
        extra = sorted(set(arguments) - {"repo", "pr"})
        if extra:
            raise Refused(f"unexpected argument(s): {', '.join(extra)}")
        repo, pr = arguments.get("repo"), arguments.get("pr")
        if not isinstance(repo, str):
            raise Refused(f"repo must be a string of the form {OWNER}/<name>")
        owner, sep, name = repo.partition("/")
        if (not sep or owner.lower() != OWNER or not _NAME_RE.fullmatch(name)
                or name in (".", "..")):
            raise Refused(f"repo must be {OWNER}/<name>; refused: {repo[:120]!r}")
        if type(pr) is not int or not 1 <= pr <= MAX_PR:
            raise Refused(f"pr must be an integer from 1 to {MAX_PR}")
        return f"{OWNER}/{name}", pr

    # ---- state (rate limit, heads already requested) -------------------------

    def _load_state(self) -> dict[str, Any]:
        """A missing file is a fresh start; anything unreadable refuses (fails closed)."""
        path = self.state_dir / "state.json"
        try:
            state = json.loads(path.read_text())
        except FileNotFoundError:
            return {"attempts": [], "requested": {}}
        except (OSError, ValueError):
            state = None
        attempts = state.get("attempts") if isinstance(state, dict) else None
        requested = state.get("requested") if isinstance(state, dict) else None
        if (not isinstance(attempts, list)
                or not all(type(t) in (int, float) for t in attempts)
                or not isinstance(requested, dict)
                or not all(isinstance(v, str) for v in requested.values())):
            raise Refused(f"broker state {path} is unreadable; it holds the rate limit, "
                          "so the broker refuses until the user repairs or removes it")
        return {"attempts": attempts, "requested": requested}

    def _save_state(self, state: dict[str, Any]) -> None:
        tmp = self.state_dir / "state.json.tmp"
        tmp.write_text(json.dumps(state))
        os.replace(tmp, self.state_dir / "state.json")

    # ---- HTTP ----------------------------------------------------------------

    def _read_key(self) -> str:
        try:
            key = self.key_file.read_text().strip()
        except OSError:
            key = ""
        if not key:
            raise RuntimeError("the CodeRabbit API key is unavailable on this host")
        if not _KEY_RE.fullmatch(key):
            raise RuntimeError("the CodeRabbit API key on this host is malformed")
        self._sent_keys.add(key)
        return key

    def _opener(self) -> urllib.request.OpenerDirector:
        handlers: list[urllib.request.BaseHandler] = [
            urllib.request.ProxyHandler({}), _NoRedirect()]
        if self.api_host.startswith("https://"):
            ctx = ssl.create_default_context(cafile=str(self.cafile))
            handlers.append(urllib.request.HTTPSHandler(context=ctx))
        return urllib.request.build_opener(*handlers)

    def _http(self, key: str, method: str, path: str,
              body: dict[str, Any] | None = None) -> tuple[int, Any]:
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(self.api_host + path, data=data, method=method)
        req.add_header("x-coderabbitai-api-key", key)
        req.add_header("Accept", "application/json")
        # Cloudflare in front of the API refuses urllib's default agent (error 1010).
        req.add_header("User-Agent", f"{SERVER_INFO['name']}/{SERVER_INFO['version']}")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            remaining = self._deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("call budget exhausted")
            timeout = min(HTTP_TIMEOUT_SEC, remaining)
            with self._opener().open(req, timeout=timeout) as resp:
                status, raw = resp.status, resp.read(MAX_RESPONSE_BYTES)
        except urllib.error.HTTPError as exc:
            with exc:
                status, raw = exc.code, exc.read(MAX_RESPONSE_BYTES)
        except (urllib.error.URLError, OSError, ValueError, http.client.HTTPException) as exc:
            # Only the exception type: its text can carry request headers.
            reason = getattr(exc, "reason", exc)
            raise RuntimeError(f"CodeRabbit API unreachable: {type(reason).__name__}") from None
        try:
            return status, json.loads(raw) if raw else None
        except ValueError:
            return status, None

    @staticmethod
    def _error_text(what: str, status: int, payload: Any) -> str:
        err = payload.get("error") if isinstance(payload, dict) else None
        if isinstance(err, dict):
            return f"{what}: HTTP {status} {err.get('code')}: {err.get('message')}"
        return f"{what}: HTTP {status}"

    def _repository_id(self, key: str, repo: str) -> str:
        token: str | None = None
        for _ in range(MAX_REPO_PAGES):
            # Documented call sends no page size; only page_token continues a listing.
            path = "/v1/repositories"
            if token:
                path += "?" + urllib.parse.urlencode({"page_token": token})
            status, payload = self._http(key, "GET", path)
            if status != 200 or not isinstance(payload, dict):
                raise RuntimeError(self._error_text("listing repositories failed",
                                                    status, payload))
            for item in payload.get("data") or []:
                if (isinstance(item, dict)
                        and str(item.get("full_name", "")).lower() == repo.lower()):
                    rid = str(item.get("id", ""))
                    if not _ID_RE.fullmatch(rid):
                        raise RuntimeError(f"CodeRabbit returned a malformed id for {repo}")
                    return rid
            nxt = payload.get("next_page_token")
            if not isinstance(nxt, str) or not nxt:
                break
            token = nxt
        raise Refused(f"{repo} is not a repository CodeRabbit reviews for this key")

    def _open_head(self, key: str, rid: str, repo: str, pr: int) -> str:
        status, payload = self._http(
            key, "GET", f"/v1/repositories/{rid}/pull-requests/{pr}")
        if status != 200 or not isinstance(payload, dict):
            raise Refused(self._error_text(f"reading {repo}#{pr} failed", status, payload))
        pull = payload.get("pull_request")
        state = pull.get("state") if isinstance(pull, dict) else None
        if state != "open":
            raise Refused(f"{repo}#{pr} is {state!r}, not open")
        head = payload.get("head_sha")
        if not isinstance(head, str) or not _SHA_RE.fullmatch(head):
            raise RuntimeError(f"CodeRabbit returned no head commit for {repo}#{pr}")
        return head

    # ---- the verb -------------------------------------------------------------

    def _acquire(self, lock: IO[str]) -> None:
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return
            except BlockingIOError:
                if time.monotonic() >= self._deadline:
                    raise Refused("another broker call is still in progress; "
                                  "try again in a minute") from None
                time.sleep(LOCK_POLL_SEC)

    def request_review(self, arguments: object) -> tuple[bool, dict[str, Any]]:
        """Returns (accepted, reply). Raises Refused when a gate says no."""
        self._deadline = time.monotonic() + CALL_BUDGET_SEC
        repo, pr = self.validate(arguments)
        self.state_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
        with open(self.state_dir / "lock", "a") as lock:
            self._acquire(lock)
            state = self._load_state()
            now = self.clock()
            attempts = [t for t in state["attempts"] if now - t < RATE_WINDOW_SEC]
            if len(attempts) >= RATE_MAX:
                wait = int(RATE_WINDOW_SEC - (now - min(attempts))) + 1
                raise Refused(f"rate limit: {RATE_MAX} requests per {RATE_WINDOW_SEC}s; "
                              f"retry in {wait}s")
            key = self._read_key()
            attempts.append(now)
            state["attempts"] = attempts
            self._save_state(state)

            rid = self._repository_id(key, repo)
            head = self._open_head(key, rid, repo, pr)
            pr_key = f"{repo}#{pr}"
            if state["requested"].get(pr_key) == head:
                raise Refused(f"a review of {pr_key} head {head} was already requested; "
                              "it takes a new commit to request another")

            status, payload = self._http(
                key, "POST", f"/v1/repositories/{rid}/pull-requests/{pr}/review", {})
            body = payload if isinstance(payload, dict) else {}
            accepted = status == 202 and body.get("accepted") is True
            if accepted:
                state["requested"][pr_key] = head
                self._save_state(state)
                return True, {"status": status, "accepted": True,
                              "message": body.get("message"),
                              "head_sha": body.get("observed_head_sha")}
            err = body.get("error") if isinstance(body.get("error"), dict) else {}
            reply: dict[str, Any] = {"status": status, "accepted": False,
                                     "code": err.get("code"), "message": err.get("message")}
            if isinstance(err.get("retry_after"), (int, float)):
                reply["retry_after"] = err["retry_after"]
            return False, reply

    # ---- output hygiene -------------------------------------------------------

    def scrub(self, text: str) -> str:
        """Remove every key sent and the one on file now, then control characters."""
        try:
            current = self.key_file.read_text().strip()
        except OSError:
            current = ""
        for key in sorted(self._sent_keys | {current}, key=len, reverse=True):
            if key:
                text = text.replace(key, "[REDACTED]")
        return _CONTROL_RE.sub("", text)


def call_tool(broker: Broker, params: object) -> dict[str, Any]:
    arguments = params.get("arguments") if isinstance(params, dict) else None
    try:
        accepted, reply = broker.request_review(arguments if arguments is not None else {})
        # Scrub before clipping: a clip could cut the key into an unmatched prefix.
        reply = {k: broker.scrub(v)[:MAX_MESSAGE_CHARS] if isinstance(v, str) else v
                 for k, v in reply.items()}
        text, is_error = json.dumps(reply), not accepted
    except Refused as exc:
        text, is_error = f"REFUSED: {exc}", True
    except Exception as exc:  # noqa: BLE001 - every failure becomes a tool error
        text, is_error = f"ERROR: {exc}", True
    result: dict[str, Any] = {"content": [{"type": "text", "text": broker.scrub(text)}]}
    if is_error:
        result["isError"] = True
    return result


def handle_message(broker: Broker, msg: dict[str, Any], out: IO[str]) -> None:
    method, msg_id = msg.get("method"), msg.get("id")

    def respond(result: Any = None, error: dict[str, Any] | None = None) -> None:
        reply: dict[str, Any] = {"jsonrpc": "2.0", "id": msg_id}
        if error is not None:
            reply["error"] = error
        else:
            reply["result"] = result
        out.write(json.dumps(reply) + "\n")
        out.flush()

    if msg_id is None:
        return  # notifications get no reply
    if method == "initialize":
        respond({"protocolVersion": "2024-11-05",
                 "capabilities": {"tools": {"listChanged": False}},
                 "serverInfo": SERVER_INFO})
    elif method == "tools/list":
        respond({"tools": [TOOL]})
    elif method == "tools/call":
        params = msg.get("params")
        name = params.get("name") if isinstance(params, dict) else None
        if name != TOOL["name"]:
            respond(error={"code": -32601, "message": "Unknown tool"})
        else:
            respond(call_tool(broker, params))
    elif method == "ping":
        respond({})
    else:
        respond(error={"code": -32601, "message": "Method not found"})


def default_state_dir() -> Path:
    """From the passwd entry, not HOME or XDG_STATE_HOME."""
    return Path(pwd.getpwuid(os.getuid()).pw_dir) / ".local" / "state" / "coderabbit-broker"


def main() -> None:
    cafile = Path(sys.argv[1]) if len(sys.argv) == 2 else None
    if cafile is None or not str(cafile).startswith("/nix/store/") or not cafile.is_file():
        sys.exit("usage: server.py /nix/store/<ca-bundle>")
    broker = Broker(api_host=API_HOST, key_file=KEY_FILE, state_dir=default_state_dir(),
                    cafile=cafile)
    for line in sys.stdin:
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        if isinstance(msg, dict):
            handle_message(broker, msg, sys.stdout)


if __name__ == "__main__":
    main()
