"""The CodeRabbit nudge broker's tool, driven as an MCP client would drive it.

Each test builds the server (modules/nixos/coderabbit-broker/server.py), calls
request_review through an in-memory mcp.Client, and serves CodeRabbit's REST
API with respx at the httpx transport. The socket service, key ownership and
the relay are vm-coderabbit-broker's.

Run: CODERABBIT_BROKER_SRC=modules/nixos/coderabbit-broker/server.py \
       python3 tests/coderabbit-broker/test_broker.py   (with mcp, httpx, respx)
"""
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import httpx
import respx
from mcp import Client

SRC = os.environ["CODERABBIT_BROKER_SRC"]
_spec = importlib.util.spec_from_file_location("coderabbit_broker", SRC)
cb = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cb)

API = "https://api.coderabbit.example"
KEY = "cr-" + "k3y" * 12
HEAD, OLDER = "a" * 40, "b" * 40
REPO = "jonathanmoregard/claude-config"
PR_PATH = "/v1/repositories/42/pull-requests/7"


class BrokerTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.key_file = Path(tmp.name) / "coderabbit-key"
        self.key_file.write_text(KEY + "\n")
        self.api = respx.mock(base_url=API, assert_all_called=False)
        self.api.start()
        self.addCleanup(self.api.stop)
        self.api.get("/v1/repositories").respond(
            json={"data": [{"id": "42", "full_name": REPO}], "next_page_token": None})
        self.pr = self.api.get(PR_PATH).respond(
            json={"pull_request": {"number": 7, "state": "open"}, "head_sha": HEAD})
        self.status = self.api.get(PR_PATH + "/review")
        self.review(None)
        self.post = self.api.post(PR_PATH + "/review").respond(
            202, json={"accepted": True, "message": "Review requested.", "observed_head_sha": HEAD})

    def review(self, status, target=HEAD):
        observation = None if status is None else {"status": status, "target_commit_sha": target}
        self.status.respond(json={"head_sha": HEAD, "review": observation})

    async def call(self, repo=REPO, pr=7):
        async with Client(cb.build(API, self.key_file)) as client:
            result = await client.call_tool("request_review", {"repo": repo, "pr": pr})
        return result.is_error, "".join(c.text for c in result.content)

    # ---- CodeRabbit's review status decides ---------------------------------

    async def test_unreviewed_head_is_requested_with_the_key_and_user_agent(self):
        is_error, text = await self.call()
        self.assertFalse(is_error, text)
        self.assertEqual(json.loads(text), {"status": 202, "accepted": True,
                                            "message": "Review requested.", "head_sha": HEAD})
        sent = self.post.calls.last.request
        self.assertEqual(sent.headers["x-coderabbitai-api-key"], KEY)
        self.assertEqual(sent.headers["user-agent"], cb.USER_AGENT)
        self.assertEqual(json.loads(sent.content), {})

    async def test_reviewed_head_is_refused(self):
        self.review("completed")
        is_error, text = await self.call()
        self.assertTrue(is_error)
        self.assertIn("already reviewed", text)
        self.assertFalse(self.post.called)

    async def test_review_in_progress_is_refused(self):
        for status in ("starting", "reviewing"):
            with self.subTest(status=status):
                self.review(status)
                is_error, text = await self.call()
                self.assertTrue(is_error)
                self.assertIn(f"in progress ({status})", text)
        self.assertFalse(self.post.called)

    async def test_review_of_an_older_commit_or_a_reopened_status_allows_a_request(self):
        cases = [("completed", OLDER), ("reviewing", OLDER),
                 ("pending", HEAD), ("failed", HEAD), ("unconfirmed", HEAD)]
        for status, target in cases:
            with self.subTest(status=status, target=target):
                self.review(status, target)
                is_error, text = await self.call()
                self.assertFalse(is_error, text)
        self.assertEqual(self.post.call_count, len(cases))

    async def test_unknown_or_unattributed_status_is_refused(self):
        for status, target in (("queued", HEAD), ("queued", OLDER), ("reviewing", None)):
            with self.subTest(status=status, target=target):
                self.review(status, target)
                is_error, _ = await self.call()
                self.assertTrue(is_error)
        self.assertFalse(self.post.called)

    async def test_unreadable_status_is_refused(self):
        for reply in (httpx.Response(503), httpx.Response(200, json={"review": None}),
                      httpx.Response(200, text="not json")):
            with self.subTest(reply=reply):
                self.status.mock(return_value=reply)
                is_error, text = await self.call()
                self.assertTrue(is_error)
                self.assertIn("review status", text)
        self.assertFalse(self.post.called)

    # ---- the PR and the repository ------------------------------------------

    async def test_pr_that_is_not_open_is_refused(self):
        self.pr.respond(json={"pull_request": {"state": "merged"}, "head_sha": HEAD})
        is_error, text = await self.call()
        self.assertTrue(is_error)
        self.assertIn("not open", text)
        self.assertFalse(self.post.called)

    async def test_repository_is_found_across_pages_ignoring_case(self):
        listing = self.api.get("/v1/repositories")
        listing.side_effect = [
            httpx.Response(200, json={"data": [{"id": "1", "full_name": "x/other"}],
                                      "next_page_token": "p2"}),
            httpx.Response(200, json={"data": [{"id": "42", "full_name": "JonathanMoregard/Claude-Config"}],
                                      "next_page_token": None}),
        ]
        is_error, text = await self.call()
        self.assertFalse(is_error, text)
        self.assertEqual(listing.calls.last.request.url.params["page_token"], "p2")

    async def test_repository_coderabbit_does_not_review_is_refused(self):
        is_error, text = await self.call(repo="jonathanmoregard/elsewhere")
        self.assertTrue(is_error)
        self.assertIn("not a repository CodeRabbit reviews", text)

    # ---- input and errors ----------------------------------------------------

    async def test_bad_input_is_refused_before_any_request(self):
        for repo, pr in (("someone/claude-config", 7), ("jonathanmoregard-evil/x", 7),
                         ("jonathanmoregard/a/b", 7), (REPO, 0), (REPO, 2**31)):
            with self.subTest(repo=repo, pr=pr):
                is_error, _ = await self.call(repo, pr)
                self.assertTrue(is_error)
        self.assertEqual(self.api.calls.call_count, 0)

    async def test_coderabbit_error_is_relayed_and_redirects_are_not_followed(self):
        self.post.respond(403, json={"error": {"code": "forbidden", "message": "no seat"}})
        is_error, text = await self.call()
        self.assertTrue(is_error)
        self.assertIn("HTTP 403 forbidden: no seat", text)
        self.pr.respond(302, headers={"Location": "https://elsewhere.example/steal"})
        is_error, text = await self.call()
        self.assertTrue(is_error)
        self.assertIn("HTTP 302", text)

    async def test_request_coderabbit_did_not_accept_is_an_error(self):
        self.post.respond(202, json={"accepted": False, "message": "PR is a draft"})
        is_error, text = await self.call()
        self.assertTrue(is_error)
        self.assertIn("PR is a draft", text)

    async def test_unreachable_api_is_an_error(self):
        self.pr.mock(side_effect=httpx.ConnectTimeout("timed out"))
        is_error, text = await self.call()
        self.assertTrue(is_error)
        self.assertIn("unreachable", text)

    # ---- the key -------------------------------------------------------------

    async def test_key_never_reaches_a_reply(self):
        echoes = [
            lambda: self.post.respond(403, json={"error": {"code": KEY, "message": f"bad {KEY}"}}),
            lambda: self.post.respond(202, json={"accepted": True, "message": f"ok {KEY}",
                                                 "observed_head_sha": KEY}),
            lambda: self.review(f"weird-{KEY}"),
            lambda: self.pr.respond(json={"pull_request": {"state": KEY}, "head_sha": HEAD}),
        ]
        for echo in echoes:
            echo()
            _, text = await self.call()
            self.assertNotIn(KEY, text)
            self.assertNotIn(KEY[3:20], text)

    async def test_missing_key_is_an_error_without_a_request(self):
        self.key_file.unlink()
        is_error, text = await self.call()
        self.assertTrue(is_error)
        self.assertIn("key", text)
        self.assertEqual(self.api.calls.call_count, 0)

    async def test_exactly_one_tool_is_listed(self):
        async with Client(cb.build(API, self.key_file)) as client:
            tools = (await client.list_tools()).tools
        self.assertEqual([t.name for t in tools], ["request_review"])


class ServiceTest(unittest.TestCase):
    def run_server(self, *argv, env=None):
        return subprocess.run([sys.executable, "-I", SRC, *argv], capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, env=env or {}, timeout=60)

    def test_api_url_must_be_https_or_loopback_http(self):
        for url in ("http://api.coderabbit.ai", "http://localhost:9", "ftp://127.0.0.1"):
            with self.subTest(url=url):
                done = self.run_server("--api-url", url)
                self.assertNotEqual(done.returncode, 0)
                self.assertIn("--api-url", done.stderr)
        for url in ("https://api.coderabbit.ai", "http://127.0.0.1:8080", "http://[::1]:8080"):
            with self.subTest(url=url):
                done = self.run_server("--api-url", url)  # accepted; then no credential
                self.assertIn("LoadCredential", done.stderr)


if __name__ == "__main__":
    unittest.main()
