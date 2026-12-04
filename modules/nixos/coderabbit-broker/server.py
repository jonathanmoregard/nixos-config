#!/usr/bin/env python3
"""coderabbit-broker: one MCP tool that asks CodeRabbit to review a PR's head.

Agents never hold the CodeRabbit API key. This stdio MCP server runs as the
`coderabbit` system user, one instance per connection to a root-owned unix
socket (modules/nixos/coderabbit-broker); Claude Code reaches it through a
socat relay. It reads the key, which only `coderabbit` can read, and exposes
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
  * at most one request per PR head: a second nudge on the same commit is
    refused until a new commit lands. A request CodeRabbit may have accepted
    (sent, but no reply, a success code, or a gateway failure) uses up the
    head; one it refused, or one that never left this host, does not.

The reply is CodeRabbit's HTTP status, error code and message, nothing else.
The key is read per call, must be one printable token, is sent only in the
request header to the API URL, and is scrubbed from every string the broker
returns.

The API URL, CA bundle and key path come from the unit's ExecStart and the
state directory from systemd's StateDirectory=, all root's configuration;
the owner is a constant. The HTTP client ignores proxy variables, follows
no redirect, and trusts only that CA bundle, not SSL_CERT_FILE/_DIR. The
unit runs it with `python3 -I`.

Protocol: MCP 2024-11-05 over stdio, JSON-RPC 2.0 line-delimited.
"""
from __future__ import annotations

import argparse
import fcntl
import http.client
import json
import os
import re
import socket
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable, Mapping
from pathlib import Path
from typing import IO, Any

OWNER = "jonathanmoregard"
RATE_MAX = 3
RATE_WINDOW_SEC = 60
# Per socket operation. A body is read by whatever has arrived and the call
# deadline is checked between reads, so a call overruns its budget by at most
# one of these: 150 + 20 s stays inside the 180 s MCP timeout.
HTTP_TIMEOUT_SEC = 20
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


class NotSent(RuntimeError):
    """A transport failure from before the request left this host."""


# Failures of the connection itself (the request is sent only once it is up).
_CONNECT_ERRORS = (ConnectionRefusedError, socket.gaierror, ssl.SSLCertVerificationError)


def _maybe_processed(status: int) -> bool:
    """Whether a reply without CodeRabbit's error envelope leaves acceptance open:
    a success code, or a server/gateway failure that can follow processing."""
    return 200 <= status < 300 or (status >= 500 and status != 503)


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
                raise NotSent("CodeRabbit API not called: the call budget is spent")
            timeout = min(HTTP_TIMEOUT_SEC, remaining)
            with self._opener().open(req, timeout=timeout) as resp:
                status, raw = resp.status, self._read_body(resp)
        except urllib.error.HTTPError as exc:
            try:
                with exc:
                    status, raw = exc.code, self._read_body(exc)
            except (OSError, ValueError, http.client.HTTPException) as inner:
                raise RuntimeError(
                    f"CodeRabbit API unreachable: {type(inner).__name__}") from None
        except (urllib.error.URLError, OSError, ValueError, http.client.HTTPException) as exc:
            # Only the exception type: its text can carry request headers.
            reason = getattr(exc, "reason", exc)
            kind = NotSent if isinstance(reason, _CONNECT_ERRORS) else RuntimeError
            raise kind(f"CodeRabbit API unreachable: {type(reason).__name__}") from None
        try:
            return status, json.loads(raw) if raw else None
        except ValueError:
            return status, None

    def _read_body(self, resp: Any) -> bytes:
        """Read to EOF or MAX_RESPONSE_BYTES, checking the call deadline between reads."""
        chunks: list[bytes] = []
        size = 0
        while size < MAX_RESPONSE_BYTES:
            if time.monotonic() >= self._deadline:
                raise TimeoutError("call budget exhausted")
            chunk = resp.read1(MAX_RESPONSE_BYTES - size)
            if not chunk:
                break
            chunks.append(chunk)
            size += len(chunk)
        return b"".join(chunks)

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
            # Keyed by CodeRabbit's repository id: a name in another letter
            # case, or after a rename, is the same pull request.
            pr_key = f"{rid}#{pr}"
            previous = state["requested"].get(pr_key)
            if previous == head:
                raise Refused(f"a review of {repo}#{pr} head {head} was already requested; "
                              "it takes a new commit to request another")
            # Reserve the head before the POST: if the reply is lost, CodeRabbit
            # may still have accepted, and a retry would review it twice.
            state["requested"][pr_key] = head
            self._save_state(state)

            def release() -> None:
                # Nothing was requested: the head stays open for another call.
                if previous is None:
                    del state["requested"][pr_key]
                else:
                    state["requested"][pr_key] = previous
                self._save_state(state)

            try:
                status, payload = self._http(
                    key, "POST", f"/v1/repositories/{rid}/pull-requests/{pr}/review", {})
            except NotSent:
                release()
                raise
            except RuntimeError as exc:
                raise RuntimeError(f"{exc}; whether CodeRabbit accepted is unknown, so head "
                                   f"{head} counts as requested") from None
            body = payload if isinstance(payload, dict) else {}
            accepted = status == 202 and body.get("accepted") is True
            if accepted:
                observed = body.get("observed_head_sha")
                if isinstance(observed, str) and _SHA_RE.fullmatch(observed) and observed != head:
                    # CodeRabbit reviews the head it saw, which a push can move.
                    state["requested"][pr_key] = observed
                    self._save_state(state)
                return True, {"status": status, "accepted": True,
                              "message": body.get("message"),
                              "head_sha": observed if isinstance(observed, str) else None}
            err = body.get("error") if isinstance(body.get("error"), dict) else {}
            if err or not _maybe_processed(status):
                # CodeRabbit's own refusal, or an edge reply (a redirect, a 4xx,
                # a 503) that never reached it.
                release()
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


def service_config(argv: list[str], environ: Mapping[str, str]) -> dict[str, Any]:
    """Broker settings from the unit's ExecStart and systemd's StateDirectory=.

    Both are root's configuration (modules/nixos/coderabbit-broker), never a
    caller's. There is no fallback state directory: the limiter must live
    where only the service user can write.
    """
    parser = argparse.ArgumentParser(prog="coderabbit-broker", exit_on_error=False)
    parser.add_argument("--api-url", required=True)
    parser.add_argument("--ca-file", required=True)
    parser.add_argument("--key-file", required=True)
    try:
        args = parser.parse_args(argv)
    except argparse.ArgumentError as exc:
        sys.exit(f"coderabbit-broker: {exc}")
    state = environ.get("STATE_DIRECTORY", "")
    if not state.startswith("/") or ":" in state:
        sys.exit("coderabbit-broker: run it as a systemd unit with one StateDirectory=")
    for flag, value in (("--ca-file", args.ca_file), ("--key-file", args.key_file)):
        if not value.startswith("/"):
            sys.exit(f"coderabbit-broker: {flag} must be an absolute path")
    return {"api_host": args.api_url, "cafile": Path(args.ca_file),
            "key_file": Path(args.key_file), "state_dir": Path(state)}


def main() -> None:
    broker = Broker(**service_config(sys.argv[1:], os.environ))
    for line in sys.stdin:
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        if isinstance(msg, dict):
            handle_message(broker, msg, sys.stdout)


if __name__ == "__main__":
    main()
