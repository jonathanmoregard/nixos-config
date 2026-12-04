"""Unit tests for modules/nixos/coderabbit-broker/server.py.

CodeRabbit is a real local HTTP server that speaks the documented REST shapes
(docs.coderabbit.ai/api); the broker's gates, HTTP client and MCP envelope are
the real code. Every refusal must happen before a request reaches CodeRabbit,
and the API key must never appear in anything the broker returns.

Run: CODERABBIT_BROKER_SRC=modules/nixos/coderabbit-broker/server.py \
       python3 tests/coderabbit-broker/test_broker.py -v
"""
import importlib.util
import io
import json
import os
import tempfile
import threading
import unittest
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


class FakeCodeRabbit:
    """The three documented operations the broker uses, plus a call log."""

    def __init__(self):
        self.calls = []  # (method, path, query, api_key header, body)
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
                return parts

            def do_GET(self):
                parts = self._record()
                if self.headers.get("x-coderabbitai-api-key") != KEY:
                    return self._send(401, {"error": {"code": "unauthenticated",
                                                      "message": "bad key"}})
                if parts.path == "/v1/repositories":
                    token = parse_qs(parts.query).get("page_token", ["0"])[0]
                    i = int(token)
                    nxt = str(i + 1) if i + 1 < len(fake.repos_pages) else None
                    return self._send(200, {"data": fake.repos_pages[i],
                                            "next_page_token": nxt})
                prefix = f"/v1/repositories/{REPO_ID}/pull-requests/"
                if parts.path.startswith(prefix):
                    n = int(parts.path[len(prefix):])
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
                if self.headers.get("x-coderabbitai-api-key") != KEY:
                    return self._send(401, {"error": {"code": "unauthenticated",
                                                      "message": "bad key"}})
                if fake.post_body is not None:
                    return self._send(fake.post_status, fake.post_body)
                return self._send(202, {"accepted": True, "message": "Review requested.",
                                        "observed_head_sha": fake.pr["head_sha"]})

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.host = f"http://127.0.0.1:{self.server.server_address[1]}"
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
        self.broker = cb.Broker(api_host=self.fake.host, key_file=self.key_file,
                                state_dir=self.tmp / "state", clock=self.clock)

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

    def test_repository_lookup_follows_pages_and_ignores_case(self):
        self.fake.repos_pages = [
            [{"id": "1", "full_name": "jonathanmoregard/other", "private": False}],
            [{"id": REPO_ID, "full_name": "JonathanMoregard/Claude-Config", "private": False}],
        ]
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertFalse(is_error, text)
        lists = [c for c in self.fake.calls if c[1] == "/v1/repositories"]
        self.assertEqual([c[2].get("page_token") for c in lists], [None, ["1"]])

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

    # ---- rate limit and once per head -----------------------------------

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

    def test_rate_limit_holds_across_broker_processes(self):
        for n in range(cb.RATE_MAX):
            self.fake.pr["head_sha"] = f"{n:040x}"
            self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.broker = cb.Broker(api_host=self.fake.host, key_file=self.key_file,
                                state_dir=self.tmp / "state", clock=self.clock)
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

    def test_rejected_request_does_not_use_up_the_head(self):
        self.fake.post_status = 503
        self.fake.post_body = {"error": {"code": "unavailable", "message": "later"}}
        self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.fake.post_body = None
        is_error, text = self.call({"repo": "jonathanmoregard/claude-config", "pr": 7})
        self.assertFalse(is_error, text)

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
