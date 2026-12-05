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
    process on this host, counted under a lock in a state file (flood
    protection, the only state the broker keeps). A call spends three requests
    of CodeRabbit's per-organization "pull requests and reviews" budget
    (10/min: the PR read, the review-status read and the review request) and
    one or more of the separate "list repositories" budget; an unreadable
    state file refuses;
  * CodeRabbit has not reviewed the current head and is not reviewing it, by
    its own review status (GET .../review, read live on every call). The
    broker keeps no record of what it requested: a request CodeRabbit took
    shows up there, and one it did not take can be made again.

The reply carries only CodeRabbit's HTTP status and whether it accepted the
request; then, when accepted, its message and the head it observed, or when
not, its error code, message and retry_after.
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
import errno
import fcntl
import http.client
import ipaddress
import json
import os
import re
import socket
import ssl
import sys
import threading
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
        f"{OWNER}/*. Use it when CodeRabbit has not reviewed the head (paused, "
        "skipped or stale). Refused for other owners, closed or merged PRs, a "
        "head CodeRabbit has reviewed or is reviewing, or more than "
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


# CodeRabbit's review status values (docs.coderabbit.ai/api/reference/get-pull-request-review).
# pending (paused, skipped, waiting), failed and unconfirmed (no recent
# progress) leave the head open to a request.
_REVIEW_DONE = "completed"
_REVIEW_RUNNING = frozenset({"starting", "reviewing"})
_REVIEW_OPEN = frozenset({"pending", "failed", "unconfirmed"})


def _text(value: object) -> str | None:
    return value if isinstance(value, str) else None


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

    # ---- state (the rate limit) ----------------------------------------------

    def _load_state(self) -> dict[str, Any]:
        path = self.state_dir / "state.json"
        try:
            state = json.loads(path.read_text())
        except FileNotFoundError:
            return {"attempts": []}
        except (OSError, ValueError):
            state = None
        attempts = state.get("attempts") if isinstance(state, dict) else None
        if (not isinstance(attempts, list)
                or not all(type(t) in (int, float) for t in attempts)):
            raise Refused(f"broker state {path} is unreadable; it holds the rate limit, "
                          "so the broker refuses until the user repairs or removes it")
        return {"attempts": attempts}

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

    def _opener(self, opened: list[socket.socket]) -> urllib.request.OpenerDirector:
        """An opener whose connections record a twin of their socket in `opened`."""
        def create(address: tuple[str, int], timeout: float = HTTP_TIMEOUT_SEC,
                   source_address: tuple[str, int] | None = None) -> socket.socket:
            # socket.create_connection gives every address the full timeout; here
            # each one gets only what is left of the call deadline.
            failure: OSError = TimeoutError("call budget exhausted")
            for family, kind, proto, _, addr in self._resolve(*address):
                left = self._deadline - time.monotonic()
                if left <= 0:
                    break
                sock = socket.socket(family, kind, proto)
                try:
                    sock.settimeout(min(timeout, left))
                    if source_address:
                        sock.bind(source_address)
                    sock.connect(addr)
                except OSError as exc:
                    sock.close()
                    failure = exc
                    continue
                opened.append(sock.dup())  # survives the TLS wrap, which detaches `sock`
                if time.monotonic() >= self._deadline:
                    # The watchdog may have fired before the socket was listed.
                    sock.close()
                    raise TimeoutError("call budget exhausted")
                return sock
            raise failure

        def connection(cls: type[http.client.HTTPConnection]) -> Callable[..., Any]:
            def make(host: str, **kwargs: Any) -> http.client.HTTPConnection:
                conn = cls(host, **kwargs)
                conn._create_connection = create  # http.client's per-connection hook
                return conn
            return make

        class Plain(urllib.request.HTTPHandler):
            def http_open(self, req: urllib.request.Request) -> Any:
                return self.do_open(connection(http.client.HTTPConnection), req)

        handlers: list[urllib.request.BaseHandler] = [
            urllib.request.ProxyHandler({}), _NoRedirect(), Plain()]
        if self.api_host.startswith("https://"):
            ctx = ssl.create_default_context(cafile=str(self.cafile))

            class Tls(urllib.request.HTTPSHandler):
                def https_open(self, req: urllib.request.Request) -> Any:
                    return self.do_open(connection(http.client.HTTPSConnection), req,
                                        context=ctx)

            handlers.append(Tls(context=ctx))
        return urllib.request.build_opener(*handlers)

    def _resolve(self, host: str, port: int) -> list[Any]:
        """getaddrinfo within what is left of the call deadline.

        A lookup cannot be interrupted, so it runs in a daemon thread that is
        abandoned at the deadline; it has no side effects to undo."""
        left = self._deadline - time.monotonic()
        if left <= 0:
            raise TimeoutError("call budget exhausted")
        outcome: dict[str, Any] = {}

        def lookup() -> None:
            try:
                outcome["addrs"] = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
            except Exception as exc:  # handed to the caller, which raises it
                outcome["error"] = exc

        worker = threading.Thread(target=lookup, daemon=True)
        worker.start()
        worker.join(left)
        if worker.is_alive():
            raise TimeoutError("resolving the API host outlasted the call budget")
        if "error" in outcome:
            raise outcome["error"]
        return outcome["addrs"]

    @staticmethod
    def _cut(opened: list[socket.socket]) -> None:
        """At the call deadline: wake any blocked handshake, send or read."""
        for sock in list(opened):
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError as exc:
                # Already disconnected, or closed by the call finishing as the timer fired.
                if exc.errno not in (errno.ENOTCONN, errno.EBADF):
                    raise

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
        remaining = self._deadline - time.monotonic()
        if remaining <= 0:
            raise RuntimeError("CodeRabbit API unreachable: TimeoutError")
        timeout = min(HTTP_TIMEOUT_SEC, remaining)
        # The socket timeout bounds each recv, not the call: a peer dripping bytes
        # would hold the lock past the MCP timeout. The watchdog bounds the call.
        opened: list[socket.socket] = []
        watchdog = threading.Timer(remaining, self._cut, (opened,))
        watchdog.daemon = True
        watchdog.start()
        try:
            with self._opener(opened).open(req, timeout=timeout) as resp:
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
            raise RuntimeError(f"CodeRabbit API unreachable: {type(reason).__name__}") from None
        finally:
            watchdog.cancel()
            for sock in opened:
                sock.close()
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
            return f"{what}: HTTP {status} {_text(err.get('code'))}: {_text(err.get('message'))}"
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
                raise Refused(f"{repo} is not a repository CodeRabbit reviews for this key")
            token = nxt
        raise RuntimeError(f"CodeRabbit's repository listing ran past {MAX_REPO_PAGES} pages "
                           f"before {repo} was found")

    def _open_head(self, key: str, rid: str, repo: str, pr: int) -> str:
        status, payload = self._http(
            key, "GET", f"/v1/repositories/{rid}/pull-requests/{pr}")
        if status != 200 or not isinstance(payload, dict):
            raise Refused(self._error_text(f"reading {repo}#{pr} failed", status, payload))
        pull = payload.get("pull_request")
        state = pull.get("state") if isinstance(pull, dict) else None
        if state != "open":
            # CodeRabbit's text verbatim: repr's escapes would hide a key from the scrub.
            raise Refused(f"{repo}#{pr} is '{_text(state)}', not open")
        head = payload.get("head_sha")
        if not isinstance(head, str) or not _SHA_RE.fullmatch(head):
            raise RuntimeError(f"CodeRabbit returned no head commit for {repo}#{pr}")
        return head

    def _check_review_status(self, key: str, rid: str, repo: str, pr: int) -> None:
        """Refuse when CodeRabbit has reviewed the current head or is reviewing it."""
        what = f"reading CodeRabbit's review status of {repo}#{pr} failed"
        status, payload = self._http(
            key, "GET", f"/v1/repositories/{rid}/pull-requests/{pr}/review")
        if status != 200 or not isinstance(payload, dict) or "review" not in payload:
            raise Refused(self._error_text(what, status, payload))
        review = payload["review"]
        head = payload.get("head_sha")
        if not isinstance(head, str) or not _SHA_RE.fullmatch(head):
            raise Refused(f"{what}: malformed reply")
        if review is None:
            return  # no usable observation: nothing shows the head reviewed
        state = review.get("status") if isinstance(review, dict) else None
        target = review.get("target_commit_sha") if isinstance(review, dict) else None
        if not isinstance(state, str):
            raise Refused(f"{what}: malformed reply")
        if state in _REVIEW_OPEN:
            return
        if state != _REVIEW_DONE and state not in _REVIEW_RUNNING:
            raise Refused(f"CodeRabbit reported review status '{self.scrub(state)[:40]}' for {repo}#{pr}, "
                          "which the broker does not know; nothing was requested")
        if not isinstance(target, str) or not _SHA_RE.fullmatch(target):
            # A running or finished review of an unnamed commit may be of the head.
            raise Refused(f"{what}: review status '{self.scrub(state)[:40]}' names no commit")
        if target != head:
            return
        if state == _REVIEW_DONE:
            raise Refused(f"CodeRabbit already reviewed {repo}#{pr} head {head}; "
                          "it takes a new commit to request another")
        raise Refused(f"CodeRabbit's review of {repo}#{pr} head {head} is in "
                      f"progress ({state}); wait for it")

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
            attempts.append(now + CALL_BUDGET_SEC)  # until the call ends: its latest request
            state["attempts"] = attempts
            self._save_state(state)
            try:
                status, payload = self._requests(key, repo, pr)
            finally:
                # A record counts from the call's last request: a killed call keeps
                # the admission record, which covers its whole budget.
                attempts[-1] = max(now, self.clock())
                self._save_state(state)
            body = payload if isinstance(payload, dict) else {}
            if status == 202 and body.get("accepted") is True:
                return True, {"status": status, "accepted": True,
                              "message": _text(body.get("message")),
                              "head_sha": _text(body.get("observed_head_sha"))}
            err = body.get("error") if isinstance(body.get("error"), dict) else {}
            # Strings only: the scrub matches the key in a string, not inside
            # structured values JSON encodes with escapes.
            reply: dict[str, Any] = {"status": status, "accepted": False,
                                     "code": _text(err.get("code")),
                                     "message": _text(err.get("message"))}
            if isinstance(err.get("retry_after"), (int, float)):
                reply["retry_after"] = err["retry_after"]
            return False, reply

    def _requests(self, key: str, repo: str, pr: int) -> tuple[int, Any]:
        """The gates that ask CodeRabbit, then the review request itself."""
        rid = self._repository_id(key, repo)
        self._open_head(key, rid, repo, pr)
        self._check_review_status(key, rid, repo, pr)
        return self._http(key, "POST", f"/v1/repositories/{rid}/pull-requests/{pr}/review", {})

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
    url = urllib.parse.urlsplit(args.api_url)
    if url.scheme == "http":
        try:
            loopback = ipaddress.ip_address(url.hostname or "").is_loopback
        except ValueError:
            loopback = False
        if not loopback:
            sys.exit("coderabbit-broker: --api-url may use plain http only to a "
                     "loopback address literal (a local fake); the key goes in a header")
    elif url.scheme != "https" or not url.hostname:
        sys.exit("coderabbit-broker: --api-url must be an https:// URL")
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
