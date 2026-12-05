"""Unit tests for modules/nixos/coderabbit-broker/server.py.

CodeRabbit is a real local HTTP server that speaks the documented REST shapes
(docs.coderabbit.ai/api); the broker's gates, HTTP client and MCP envelope are
the real code. Every refusal must happen before a request reaches CodeRabbit,
and the API key must never appear in anything the broker returns.

Run: CODERABBIT_BROKER_SRC=modules/nixos/coderabbit-broker/server.py \
       nix shell nixpkgs#openssl -c python3 tests/coderabbit-broker/test_broker.py -v
The TLS trust test needs `openssl` on PATH and fails (not skips) without it;
the flake check provides it.
"""
import importlib.util
import io
import json
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

HERE = Path(__file__).resolve().parent
SRC = os.environ.get(
    "CODERABBIT_BROKER_SRC",
    str(HERE.parents[1] / "modules" / "nixos" / "coderabbit-broker" / "server.py"),
)
spec = importlib.util.spec_from_file_location("coderabbit_broker", SRC)
cb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cb)

KEY = "cr-" + "k3y" * 12
HEAD = "a" * 40
HEAD2 = "b" * 40
REPO_ID = "987654321"


class _QuietServer(ThreadingHTTPServer):
    """A client that gave up (the budget tests) is expected, not an error."""

    def handle_error(self, request, client_address):
        if not isinstance(sys.exc_info()[1], (BrokenPipeError, ConnectionResetError)):
            super().handle_error(request, client_address)


class FakeCodeRabbit:
    """The four documented operations the broker uses, plus a call log."""

    def __init__(self, tls_cert=None):
        self.calls = []  # (method, path, query, api_key header, body)
        self.user_agents = []  # User-Agent of every request, in order
        self.redirect_to = None  # set -> every request answers 302 to this URL
        self.pr_delay = 0.0  # seconds the PR read takes
        self.on_list = None  # called on every repository listing request
        self.before_post_reply = None  # called after the POST arrives, before the reply
        self.observed_head = None  # the 202's observed_head_sha; None -> the PR's head
        # CodeRabbit's review observation (GET .../review); None is `review: null`.
        # An accepted POST starts a review of the head, as CodeRabbit does.
        self.review = None
        self.review_head = None  # the status reply's head_sha; None is the PR's head
        self.review_reply = None  # (status, body) overriding the review-status reply
        self.drip_post_sec = 0.0  # >0: the POST reply body arrives one byte per this many seconds
        self.drip_headers_sec = 0.0  # >0: the POST reply's headers arrive one byte per this many s
        self.repos_pages = [[{"id": REPO_ID, "full_name": "jonathanmoregard/claude-config",
                              "private": False}]]
        self.pr = {"state": "open", "head_sha": HEAD, "number": 7}
        self.post_status = 202
        self.post_body = None  # None -> the documented 202 body
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def _send(self, status, body):
                data = json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def _record(self, body=None):
                parts = urlsplit(self.path)
                fake.calls.append((self.command, parts.path, parse_qs(parts.query),
                                   self.headers.get("x-coderabbitai-api-key"), body))
                fake.user_agents.append(self.headers.get("User-Agent"))
                return parts

            def _redirect(self):
                self.send_response(302)
                self.send_header("Location", fake.redirect_to + self.path)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def do_GET(self):
                parts = self._record()
                if fake.redirect_to:
                    return self._redirect()
                if self.headers.get("x-coderabbitai-api-key") != KEY:
                    return self._send(401, {"error": {"code": "unauthenticated",
                                                      "message": "bad key"}})
                if parts.path == "/v1/repositories":
                    if fake.on_list is not None:
                        fake.on_list()
                    if "page_size" in parse_qs(parts.query):
                        # The live API answers 400 to this undocumented parameter.
                        return self._send(400, {"error": {"code": "invalid_request",
                                                          "message": "page_size"}})
                    token = parse_qs(parts.query).get("page_token", ["0"])[0]
                    i = int(token)
                    nxt = str(i + 1) if i + 1 < len(fake.repos_pages) else None
                    return self._send(200, {"data": fake.repos_pages[i],
                                            "next_page_token": nxt})
                prefix = f"/v1/repositories/{REPO_ID}/pull-requests/"
                if parts.path.startswith(prefix) and parts.path.endswith("/review"):
                    if fake.review_reply is not None:
                        return self._send(*fake.review_reply)
                    return self._send(200, {
                        "head_sha": fake.review_head or fake.pr["head_sha"],
                        "review": fake.review})
                if parts.path.startswith(prefix):
                    n = int(parts.path[len(prefix):])
                    time.sleep(fake.pr_delay)
                    if n != fake.pr["number"]:
                        return self._send(404, {"error": {"code": "not_found",
                                                          "message": "no such PR"}})
                    return self._send(200, {
                        "pull_request": {"id": "1", "number": n, "state": fake.pr["state"],
                                         "draft": False, "author": {"login": "bot"}},
                        "head_sha": fake.pr["head_sha"], "head_changed": False,
                    })
                return self._send(404, {"error": {"code": "not_found", "message": "?"}})

            def do_POST(self):
                length = int(self.headers.get("Content-Length") or 0)
                body = self.rfile.read(length).decode()
                self._record(body)
                if fake.redirect_to:
                    return self._redirect()
                if self.headers.get("x-coderabbitai-api-key") != KEY:
                    return self._send(401, {"error": {"code": "unauthenticated",
                                                      "message": "bad key"}})
                if fake.post_body is not None:
                    if fake.before_post_reply is not None:
                        fake.before_post_reply()
                    return self._send(fake.post_status, fake.post_body)
                fake.review = {"status": "starting", "reason": None,
                               "target_commit_sha": fake.pr["head_sha"]}
                if fake.before_post_reply is not None:
                    fake.before_post_reply()
                body = {"accepted": True, "message": "Review requested.",
                        "observed_head_sha": fake.observed_head or fake.pr["head_sha"]}
                if fake.drip_headers_sec:
                    return self._drip_headers(fake.drip_headers_sec)
                if fake.drip_post_sec:
                    return self._drip(202, body, fake.drip_post_sec)
                return self._send(202, body)

            def _drip_headers(self, every):
                head = b"HTTP/1.0 202 Accepted\r\nX-Pad: " + b"a" * 400 + b"\r\n\r\n{}"
                for byte in head:
                    self.wfile.write(bytes([byte]))
                    self.wfile.flush()
                    time.sleep(every)

            def _drip(self, status, body, every):
                data = json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                for byte in data:
                    self.wfile.write(bytes([byte]))
                    self.wfile.flush()
                    time.sleep(every)

        self.server = _QuietServer(("127.0.0.1", 0), Handler)
        scheme = "http"
        if tls_cert is not None:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(*tls_cert)
            self.server.socket = ctx.wrap_socket(self.server.socket, server_side=True)
            scheme = "https"
        self.host = f"{scheme}://127.0.0.1:{self.server.server_address[1]}"
        self.thread = threading.Thread(target=self.server.serve_forever,
                                       kwargs={"poll_interval": 0.02}, daemon=True)
        self.thread.start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()

    def posts(self):
        return [c for c in self.calls if c[0] == "POST"]


class Clock:
    def __init__(self):
        self.t = 1_800_000_000.0

    def __call__(self):
        return self.t


class BrokerTest(unittest.TestCase):
    def setUp(self):
        self.fake = FakeCodeRabbit()
        self.addCleanup(self.fake.close)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.key_file = self.tmp / "coderabbit-api-key"
        self.key_file.write_text(KEY + "\n")
        self.clock = Clock()
        self.cafile = self.tmp / "no-ca.pem"
        self.broker = self.make_broker()

    def make_broker(self, api_host=None, cafile=None):
        return cb.Broker(api_host=api_host or self.fake.host, key_file=self.key_file,
                         state_dir=self.tmp / "state", cafile=cafile or self.cafile,
                         clock=self.clock)

    def call(self, arguments):
        """One MCP tools/call through the real envelope; returns (is_error, text)."""
        out = io.StringIO()
        cb.handle_message(self.broker, {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                        "params": {"name": "request_review",
                                                   "arguments": arguments}}, out)
        resp = json.loads(out.getvalue())
        self.assertNotIn(KEY, out.getvalue())
        result = resp["result"]
        return bool(result.get("isError")), result["content"][0]["text"]

    # ---- owner and input validation ------------------------------------

    def test_wrong_owner_refused_before_any_request(self):
        is_error, text = self.call({"repo": "someone-else/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertIn("jonathanmoregard", text)
        self.assertEqual(self.fake.calls, [])

    def test_owner_prefix_lookalike_refused(self):
        for repo in ("jonathanmoregard-evil/x", "evil/jonathanmoregard",
                     "jonathanmoregard/../x", "jonathanmoregard/a/b", "jonathanmoregard/",
                     "jonathanmoregard/x y", "jonathanmoregard"):
            with self.subTest(repo=repo):
                is_error, _ = self.call({"repo": repo, "pr": 7})
                self.assertTrue(is_error)
        self.assertEqual(self.fake.calls, [])

    def test_bad_pr_numbers_refused(self):
        for pr in (0, -1, True, "7", 7.0, 2**31, None):
            with self.subTest(pr=pr):
                is_error, _ = self.call({"repo": "jonathanmoregard/claude-config", "pr": pr})
                self.assertTrue(is_error)
        self.assertEqual(self.fake.calls, [])

    def test_extra_argument_refused(self):
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7,
                                    "host": "https://evil.example"})
        self.assertTrue(is_error)
        self.assertIn("host", text)
        self.assertEqual(self.fake.calls, [])

    # ---- PR state --------------------------------------------------------

    def test_closed_pr_refused_without_post(self):
        for state in ("closed", "merged"):
            with self.subTest(state=state):
                self.fake.pr["state"] = state
                is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
                self.assertTrue(is_error)
                self.assertIn(state, text)
        self.assertEqual(self.fake.posts(), [])

    def test_unknown_pr_refused_without_post(self):
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 8})
        self.assertTrue(is_error)
        self.assertIn("404", text)
        self.assertEqual(self.fake.posts(), [])

    def test_repo_without_coderabbit_refused_without_post(self):
        is_error, text = self.call({"repo": "jonathanmoregard/not-installed", "pr": 7})
        self.assertTrue(is_error)
        self.assertIn("not-installed", text)
        self.assertEqual(self.fake.posts(), [])

    # ---- the happy path --------------------------------------------------

    def test_open_pr_requests_review_and_returns_status_and_message(self):
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertFalse(is_error, text)
        self.assertEqual(json.loads(text), {"status": 202, "accepted": True,
                                            "message": "Review requested.",
                                            "head_sha": HEAD})
        (post,) = self.fake.posts()
        self.assertEqual(post[1], f"/v1/repositories/{REPO_ID}/pull-requests/7/review")
        self.assertEqual(post[3], KEY)
        self.assertEqual(json.loads(post[4]), {})

    def test_every_request_names_the_broker_as_user_agent(self):
        # Cloudflare in front of the API refuses urllib's default agent (1010).
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertFalse(is_error, text)
        self.assertEqual(len(self.fake.user_agents), 4)  # list, PR, review status, POST
        self.assertEqual(set(self.fake.user_agents), {"coderabbit-broker/1.0.0"})

    def test_repository_listing_sends_no_page_size(self):
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertFalse(is_error, text)
        lists = [c for c in self.fake.calls if c[1] == "/v1/repositories"]
        self.assertEqual([c[2] for c in lists], [{}])

    def test_repository_lookup_follows_pages_and_ignores_case(self):
        self.fake.repos_pages = [
            [{"id": "1", "full_name": "jonathanmoregard/other", "private": False}],
            [{"id": REPO_ID, "full_name": "JonathanMoregard/Claude-Config", "private": False}],
        ]
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertFalse(is_error, text)
        lists = [c for c in self.fake.calls if c[1] == "/v1/repositories"]
        self.assertEqual([c[2].get("page_token") for c in lists], [None, ["1"]])

    def test_a_listing_cut_at_the_page_cap_is_not_reported_as_missing(self):
        other = [{"id": "1", "full_name": "jonathanmoregard/other", "private": False}]
        self.fake.repos_pages = [other] * cb.MAX_REPO_PAGES + [
            [{"id": REPO_ID, "full_name": "jonathanmoregard/claude-config", "private": False}]]
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertNotIn("not a repository CodeRabbit reviews", text)
        self.assertIn(f"{cb.MAX_REPO_PAGES} pages", text)
        self.assertEqual(self.fake.posts(), [])

    def test_coderabbit_error_is_relayed_as_status_code_and_message(self):
        self.fake.post_status = 429
        self.fake.post_body = {"error": {"code": "rate_limit_exceeded",
                                         "message": "Too many requests.", "retry_after": 30}}
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertEqual(json.loads(text), {"status": 429, "accepted": False,
                                            "code": "rate_limit_exceeded",
                                            "message": "Too many requests.",
                                            "retry_after": 30})

    # ---- the key never leaves ------------------------------------------

    def test_key_echoed_by_coderabbit_is_redacted(self):
        self.fake.post_status = 403
        self.fake.post_body = {"error": {"code": "forbidden",
                                         "message": f"key {KEY} has no seat"}}
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertNotIn(KEY, text)
        self.assertIn("[REDACTED]", text)

    def test_missing_key_file_errors_without_request(self):
        self.key_file.unlink()
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertIn("key", text.lower())
        self.assertEqual(self.fake.calls, [])

    def test_unreachable_api_errors_without_key(self):
        self.fake.close()
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertNotIn(KEY, text)

    def test_wrong_key_is_relayed_without_key(self):
        self.key_file.write_text("cr-wrong-" + KEY)
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertIn("401", text)
        self.assertNotIn("cr-wrong-", text)

    # ---- rate limit and repeat requests ---------------------------------

    def test_rate_limit_refuses_before_request_then_recovers(self):
        for n in range(cb.RATE_MAX):
            self.fake.pr["head_sha"] = f"{n:040x}"
            is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
            self.assertFalse(is_error, text)
        before = len(self.fake.calls)
        self.fake.pr["head_sha"] = HEAD2
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertIn("rate limit", text)
        self.assertEqual(len(self.fake.calls), before)
        self.clock.t += cb.RATE_WINDOW_SEC + 1
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertFalse(is_error, text)

    def test_a_slow_call_counts_from_when_it_ends(self):
        # A call that ends a window after it began still spent its requests late.
        def slow_listing():
            self.clock.t += cb.RATE_WINDOW_SEC + 1
            self.fake.on_list = None
        self.fake.on_list = slow_listing
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertFalse(is_error, text)
        for n in range(cb.RATE_MAX - 1):
            self.fake.pr["head_sha"] = f"{n:040x}"
            is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
            self.assertFalse(is_error, text)
        self.fake.pr["head_sha"] = HEAD2
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertIn("rate limit", text)

    def test_a_call_in_flight_is_recorded_until_its_budget_ends(self):
        # A worker killed mid-call never writes its end: the record on disk must
        # already cover every request the call could still make.
        started = self.clock.t
        seen = []
        self.fake.on_list = lambda: seen.append(
            json.loads((self.tmp / "state" / "state.json").read_text())["attempts"])
        self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertGreaterEqual(seen[0][-1], started + cb.CALL_BUDGET_SEC)

    def test_rate_limit_holds_across_broker_processes(self):
        for n in range(cb.RATE_MAX):
            self.fake.pr["head_sha"] = f"{n:040x}"
            self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.broker = self.make_broker()
        self.fake.pr["head_sha"] = HEAD2
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertIn("rate limit", text)

    def test_failed_requests_count_toward_the_rate_limit(self):
        # Every attempt spends the organization's shared budget, accepted or not.
        self.fake.post_status = 503
        self.fake.post_body = {"error": {"code": "unavailable", "message": "later"}}
        for _ in range(cb.RATE_MAX):
            self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        before = len(self.fake.calls)
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertIn("rate limit", text)
        self.assertEqual(len(self.fake.calls), before)

    # ---- live review status, no bookkeeping ------------------------------

    def _review(self, status, target=HEAD):
        self.fake.review = {"status": status, "reason": None, "target_commit_sha": target,
                            "updated_at": "2026-12-04T18:00:00Z"}

    def test_head_coderabbit_already_reviewed_is_refused_without_post(self):
        self._review("completed")
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertIn("already reviewed", text)
        self.assertIn(HEAD, text)
        self.assertEqual(self.fake.posts(), [])

    def test_review_in_progress_on_head_is_refused_without_post(self):
        for status in ("starting", "reviewing"):
            with self.subTest(status=status):
                self._review(status)
                is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
                self.assertTrue(is_error)
                self.assertIn(f"in progress ({status})", text)
        self.assertEqual(self.fake.posts(), [])

    def test_a_review_naming_no_commit_refuses_without_post(self):
        # Without a readable target, a running or finished review may be of the head.
        for status in ("completed", "starting", "reviewing", "queued"):
            for target in (None, "not-a-sha"):
                with self.subTest(status=status, target=target):
                    self.clock.t += cb.RATE_WINDOW_SEC + 1
                    self._review(status, target=target)
                    is_error, text = self.call({"repo": "jonathanmoregard/claude-config",
                                                "pr": 7})
                    self.assertTrue(is_error)
                    self.assertIn("review status", text)
        self.assertEqual(self.fake.posts(), [])

    def test_a_review_of_an_older_commit_does_not_block_the_head(self):
        for status in ("completed", "reviewing"):
            with self.subTest(status=status):
                self._review(status, target=HEAD2)
                is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
                self.assertFalse(is_error, text)

    def test_paused_failed_or_stale_review_of_head_can_be_requested(self):
        for status in ("pending", "failed", "unconfirmed"):
            with self.subTest(status=status):
                self._review(status)
                is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
                self.assertFalse(is_error, text)
        self.assertEqual(len(self.fake.posts()), 3)

    def test_the_status_reply_head_is_the_head_compared(self):
        # A push between the PR read and the status read: the newer head is unreviewed.
        self._review("completed")
        self.fake.review_head = HEAD2
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertFalse(is_error, text)

    def test_unreadable_review_status_refuses_without_post(self):
        for reply in ((503, {"error": {"code": "unavailable", "message": "later"}}),
                      (200, {"head_sha": HEAD}),
                      (200, {"review": None}),
                      (200, {"head_sha": "not-a-sha", "review": None})):
            with self.subTest(reply=reply):
                self.clock.t += cb.RATE_WINDOW_SEC + 1
                self.fake.review_reply = reply
                is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
                self.assertTrue(is_error)
                self.assertIn("review status", text)
        self.assertEqual(self.fake.posts(), [])

    def test_unknown_review_status_refuses_without_post(self):
        for target in (HEAD, HEAD2):  # an unknown status means nothing, whatever its commit
            with self.subTest(target=target):
                self._review("queued", target=target)
                is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
                self.assertTrue(is_error)
                self.assertIn("queued", text)
        self.assertEqual(self.fake.posts(), [])

    def test_a_request_coderabbit_did_not_take_can_be_retried(self):
        # No bookkeeping: whatever the failure, CodeRabbit's status decides the retry.
        self.fake.post_status = 504
        self.fake.post_body = {"x": 1}
        self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.fake.post_body = None
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertFalse(is_error, text)
        self.assertEqual(len(self.fake.posts()), 2)

    def test_second_request_for_same_head_refused(self):
        is_error, _ = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertFalse(is_error)
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertIn(HEAD, text)
        self.assertEqual(len(self.fake.posts()), 1)
        self.fake.pr["head_sha"] = HEAD2
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertFalse(is_error, text)

    def test_a_lost_acceptance_is_not_requested_twice(self):
        # The POST arrived; its reply did not. CodeRabbit's status shows the review.
        self._with_budget(0.5)
        self.fake.before_post_reply = lambda: time.sleep(1.0)
        is_error, _ = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.fake.before_post_reply = None
        cb.CALL_BUDGET_SEC = 150
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertIn("in progress (starting)", text)
        self.assertEqual(len(self.fake.posts()), 1)

    def test_a_dripping_reply_does_not_outlast_the_budget(self):
        self._with_budget(0.5)
        self.fake.drip_post_sec = 0.05  # ~100 bytes -> ~5 s
        started = time.monotonic()
        is_error, _ = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertLess(time.monotonic() - started, 1.5)

    def test_concurrent_brokers_post_once_per_head(self):
        # Each Claude session runs its own broker process on one state dir.
        self.fake.pr_delay = 0.2
        brokers = [self.make_broker() for _ in range(cb.RATE_MAX)]
        threads = [threading.Thread(target=cb.handle_message, args=(
            b, {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": {"name": "request_review",
                           "arguments": {"repo": "jonathanmoregard/claude-config", "pr": 7}}},
            io.StringIO())) for b in brokers]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        self.assertEqual(len(self.fake.posts()), 1)

    def _with_budget(self, seconds):
        old = cb.CALL_BUDGET_SEC
        cb.CALL_BUDGET_SEC = seconds
        self.addCleanup(setattr, cb, "CALL_BUDGET_SEC", old)

    def test_dripping_reply_headers_do_not_outlast_the_budget(self):
        # Each byte beats the socket timeout; only a whole-call deadline stops it.
        self._with_budget(0.5)
        self.fake.drip_headers_sec = 0.05  # ~420 bytes -> ~20 s
        started = time.monotonic()
        is_error, _ = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertLess(time.monotonic() - started, 1.5)

    def test_unanswered_connects_do_not_outlast_the_budget(self):
        # Every resolved address of the API gets a connect; together they stay in budget.
        self._with_budget(1.0)
        hole = socket.socket()
        hole.bind(("127.0.0.1", 0))
        hole.listen(0)
        self.addCleanup(hole.close)
        filler = []
        for _ in range(3):  # fill the backlog: later SYNs go unanswered
            s = socket.socket()
            s.setblocking(False)
            s.connect_ex(hole.getsockname())
            filler.append(s)
        self.addCleanup(lambda: [s.close() for s in filler])
        dead = (socket.AF_INET, socket.SOCK_STREAM, 6, "", hole.getsockname())
        with mock.patch("socket.getaddrinfo", return_value=[dead] * 4):
            started = time.monotonic()
            is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
            elapsed = time.monotonic() - started
        self.assertTrue(is_error)
        self.assertLess(elapsed, 1.6, text)

    def test_a_connect_that_ends_after_the_deadline_is_not_used(self):
        # The watchdog fired while the connect was still running, so it cut nothing.
        self._with_budget(1.0)
        self.fake.drip_headers_sec = 0.05  # only the POST's reply drips
        real = socket.socket.connect
        connects = []

        def late(sock, addr):
            connects.append(addr)
            if len(connects) == 4:  # list, PR, status, then the POST
                time.sleep(max(0.0, self.broker._deadline - time.monotonic()) + 0.2)
            return real(sock, addr)

        with mock.patch.object(socket.socket, "connect", late):
            started = time.monotonic()
            is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
            elapsed = time.monotonic() - started
        self.assertTrue(is_error)
        self.assertEqual(len(connects), 4)
        self.assertLess(elapsed, 2.0, text)

    def test_a_hung_resolver_does_not_outlast_the_budget(self):
        self._with_budget(0.5)
        real = socket.getaddrinfo

        def slow(*args, **kwargs):
            time.sleep(3)
            return real(*args, **kwargs)

        with mock.patch("socket.getaddrinfo", slow):
            started = time.monotonic()
            is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
            elapsed = time.monotonic() - started
        self.assertTrue(is_error)
        self.assertLess(elapsed, 1.5, text)
        self.assertEqual(self.fake.calls, [])

    def test_a_slow_call_elsewhere_does_not_outlast_the_budget(self):
        # One session's slow call must not hang another past the MCP timeout.
        self._with_budget(10)
        self.fake.pr_delay = 2.0
        first = threading.Thread(target=self.call,
                                 args=({"repo": "jonathanmoregard/claude-config", "pr": 7},))
        first.start()
        time.sleep(0.2)  # the first call now holds the lock, with a long budget
        cb.CALL_BUDGET_SEC = 0.5
        self.broker = self.make_broker()
        started = time.monotonic()
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        elapsed = time.monotonic() - started
        first.join()
        self.assertTrue(is_error)
        self.assertIn("another broker call", text)
        self.assertLess(elapsed, 1.5, text)

    def test_a_slow_api_does_not_outlast_the_budget(self):
        self._with_budget(0.5)
        self.fake.pr_delay = 2.0
        started = time.monotonic()
        is_error, _ = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertLess(time.monotonic() - started, 1.5)
        self.assertEqual(self.fake.posts(), [])

    def test_unreadable_state_refuses_before_any_request(self):
        state = self.tmp / "state"
        state.mkdir()
        (state / "state.json").write_text("{not json")
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertIn("state", text)
        self.assertEqual(self.fake.calls, [])

    def test_service_config_comes_from_argv_and_state_directory(self):
        argv = ["--api-url", "https://api.coderabbit.ai", "--ca-file", "/nix/store/x-ca.crt",
                "--key-file", "/run/agenix/coderabbit-broker-key"]
        cfg = cb.service_config(argv, {"STATE_DIRECTORY": "/var/lib/coderabbit-broker"})
        self.assertEqual(cfg, {"api_host": "https://api.coderabbit.ai",
                               "cafile": Path("/nix/store/x-ca.crt"),
                               "key_file": Path("/run/agenix/coderabbit-broker-key"),
                               "state_dir": Path("/var/lib/coderabbit-broker")})

    def test_service_refuses_to_start_without_its_state_directory(self):
        # Without systemd's StateDirectory the limiter would live somewhere
        # its callers can write; there is no fallback.
        argv = ["--api-url", "https://api.coderabbit.ai", "--ca-file", "/nix/store/x-ca.crt",
                "--key-file", "/run/agenix/coderabbit-broker-key"]
        for env in ({}, {"STATE_DIRECTORY": "relative"}, {"STATE_DIRECTORY": "/a:/b"}):
            with self.subTest(env=env), self.assertRaises(SystemExit):
                cb.service_config(argv, env)

    def test_plain_http_api_url_must_be_a_loopback_literal(self):
        env = {"STATE_DIRECTORY": "/var/lib/coderabbit-broker"}
        rest = ["--ca-file", "/nix/store/x-ca.crt", "--key-file", "/k"]
        for url in ("http://api.coderabbit.ai", "http://localhost:9", "http://10.0.0.1:9",
                    "ftp://127.0.0.1", "api.coderabbit.ai"):
            with self.subTest(url=url), self.assertRaises(SystemExit):
                cb.service_config(["--api-url", url] + rest, env)
        for url in ("https://api.coderabbit.ai", "http://127.0.0.1:8080", "http://[::1]:8080"):
            with self.subTest(url=url):
                self.assertEqual(cb.service_config(["--api-url", url] + rest, env)["api_host"],
                                 url)

    def test_service_refuses_incomplete_argv(self):
        env = {"STATE_DIRECTORY": "/var/lib/coderabbit-broker"}
        for argv in ([], ["--api-url", "https://x"],
                     ["--api-url", "https://x", "--ca-file", "rel", "--key-file", "/k"]):
            with self.subTest(argv=argv), self.assertRaises(SystemExit):
                cb.service_config(argv, env)

    # ---- the key cannot be steered elsewhere ------------------------------

    def test_redirect_is_not_followed(self):
        other = FakeCodeRabbit()
        self.addCleanup(other.close)
        self.fake.redirect_to = other.host
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertEqual(other.calls, [])
        self.assertTrue(is_error)
        self.assertIn("302", text)

    def test_proxy_environment_is_ignored(self):
        proxy = FakeCodeRabbit()
        self.addCleanup(proxy.close)
        names = ("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "all_proxy",
                 "ALL_PROXY", "no_proxy", "NO_PROXY")
        saved = {n: os.environ.get(n) for n in names}
        for n in names:
            os.environ.pop(n, None)
        for n in names[:6]:
            os.environ[n] = proxy.host
        try:
            is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        finally:
            for n, v in saved.items():
                if v is None:
                    os.environ.pop(n, None)
                else:
                    os.environ[n] = v
        self.assertFalse(is_error, text)
        self.assertEqual(proxy.calls, [])

    def _self_signed(self, name):
        openssl = shutil.which("openssl")
        if openssl is None:
            self.fail("openssl is required for the TLS trust tests")
        cert, key = self.tmp / f"{name}.pem", self.tmp / f"{name}.key"
        subprocess.run([openssl, "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
                        "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1",
                        "-keyout", str(key), "-out", str(cert)],
                       check=True, capture_output=True)
        return cert, key

    def test_ssl_cert_file_cannot_swap_the_trust_anchor(self):
        attacker = self._self_signed("attacker")
        pinned, _ = self._self_signed("pinned")
        mitm = FakeCodeRabbit(tls_cert=attacker)
        self.addCleanup(mitm.close)
        saved = {n: os.environ.get(n) for n in ("SSL_CERT_FILE", "SSL_CERT_DIR")}
        os.environ["SSL_CERT_FILE"] = str(attacker[0])
        os.environ.pop("SSL_CERT_DIR", None)
        try:
            self.broker = self.make_broker(api_host=mitm.host, cafile=pinned)
            is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        finally:
            for n, v in saved.items():
                if v is None:
                    os.environ.pop(n, None)
                else:
                    os.environ[n] = v
        self.assertEqual(mitm.calls, [])
        self.assertTrue(is_error)
        self.assertIn("SSL", text)
        # Control: the pinned bundle is what decides trust.
        self.broker = self.make_broker(api_host=mitm.host, cafile=attacker[0])
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertFalse(is_error, text)
        self.assertNotEqual(mitm.calls, [])

    def test_key_with_inner_newline_is_never_echoed(self):
        self.key_file.write_text("cr-first-half\nsecond-half\n")
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertNotIn("first-half", text)
        self.assertNotIn("second-half", text)
        self.assertIn("malformed", text)
        self.assertEqual(self.fake.calls, [])

    def test_key_rotated_during_the_call_is_still_redacted(self):
        # agenix may replace the file between the request and the reply.
        self.fake.post_status = 403
        self.fake.post_body = {"error": {"code": "forbidden", "message": f"key {KEY} no seat"}}
        self.fake.before_post_reply = lambda: self.key_file.write_text("cr-" + "n3w" * 12)
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertEqual(self.key_file.read_text(), "cr-" + "n3w" * 12)  # it did rotate
        self.assertTrue(is_error)
        self.assertNotIn(KEY, text)

    def test_a_key_inside_a_structured_error_field_is_never_echoed(self):
        # A key JSON must escape (a quote) slips past a scrub of the encoded reply.
        quoted = 'cr-"' + "q7" * 12
        self.key_file.write_text(quoted + "\n")
        self.fake.post_status = 403
        self.fake.post_body = {"error": {"code": {"k": quoted}, "message": [quoted]}}
        with mock.patch.dict(globals(), {"KEY": quoted}):
            is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertNotIn(quoted, text)
        self.assertNotIn(json.dumps(quoted)[1:-1], text)

    def test_a_key_inside_a_structured_gate_error_is_never_echoed(self):
        # The gates' error text quotes CodeRabbit's code and message; repr escapes a backslash.
        slashed = "cr-\\" + "s9" * 12
        self.key_file.write_text(slashed + "\n")
        self.fake.review_reply = (403, {"error": {"code": {"k": slashed}, "message": [slashed]}})
        with mock.patch.dict(globals(), {"KEY": slashed}):
            is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertIn("HTTP 403", text)
        self.assertNotIn("s9s9s9", text)

    def test_a_key_echoed_as_a_status_is_never_echoed(self):
        slashed = "cr-\\" + "s9" * 12
        self.key_file.write_text(slashed + "\n")
        with mock.patch.dict(globals(), {"KEY": slashed}):
            for where in ("review", "pr"):
                with self.subTest(where=where):
                    self.clock.t += cb.RATE_WINDOW_SEC + 1
                    if where == "review":
                        self._review(slashed)
                    else:
                        self.fake.pr["state"] = slashed
                    is_error, text = self.call({"repo": "jonathanmoregard/claude-config",
                                                "pr": 7})
                    self.assertTrue(is_error)
                    self.assertNotIn("s9s9s9", text)

    def test_a_long_key_echoed_as_a_status_is_redacted_before_the_clip(self):
        long_key = "cr-" + "L0ng" * 15  # longer than the status clip
        self.key_file.write_text(long_key + "\n")
        self._review(long_key)
        with mock.patch.dict(globals(), {"KEY": long_key}):
            is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertNotIn("L0ngL0ng", text)

    def test_key_cut_by_the_message_clip_is_still_redacted(self):
        self.fake.post_status = 403
        self.fake.post_body = {"error": {"code": "forbidden",
                                         "message": "x" * (cb.MAX_MESSAGE_CHARS - 10) + KEY}}
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertTrue(is_error)
        self.assertNotIn(KEY[:10], text)

    # ---- MCP envelope ----------------------------------------------------

    def test_exactly_one_tool_is_listed(self):
        out = io.StringIO()
        cb.handle_message(self.broker, {"jsonrpc": "2.0", "id": 1, "method": "tools/list"}, out)
        tools = json.loads(out.getvalue())["result"]["tools"]
        self.assertEqual([t["name"] for t in tools], ["request_review"])
        self.assertFalse(tools[0]["inputSchema"]["additionalProperties"])

    def test_unknown_tool_is_an_error(self):
        out = io.StringIO()
        cb.handle_message(self.broker, {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                        "params": {"name": "get_key", "arguments": {}}}, out)
        self.assertIn("error", json.loads(out.getvalue()))
        self.assertEqual(self.fake.calls, [])

    def test_notification_gets_no_reply(self):
        out = io.StringIO()
        cb.handle_message(self.broker, {"jsonrpc": "2.0",
                                        "method": "notifications/initialized"}, out)
        self.assertEqual(out.getvalue(), "")



if __name__ == "__main__":
    unittest.main()
