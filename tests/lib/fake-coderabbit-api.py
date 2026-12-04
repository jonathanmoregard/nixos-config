"""A loopback stand-in for the four CodeRabbit REST operations the broker uses.

usage: fake-coderabbit-api.py <port> <expected-key-file> <log>

Knows one repository (jonathanmoregard/claude-config, id 42) with open PR 7
at head HEAD. Like CodeRabbit, an accepted review request starts a review of
the head, which the review status (GET .../review) then reports. Every request is appended to <log> as one JSON line:
method, path, whether the x-coderabbitai-api-key header matched, User-Agent.
A request with the wrong key gets 401.
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT, KEY_FILE, LOG = int(sys.argv[1]), sys.argv[2], sys.argv[3]
EXPECTED = open(KEY_FILE).read().strip()
HEAD = "c" * 40
REVIEW = None  # CodeRabbit's review observation; None until a review is requested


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

    def _record(self):
        ok = self.headers.get("x-coderabbitai-api-key") == EXPECTED
        with open(LOG, "a") as log:
            log.write(json.dumps({"method": self.command, "path": self.path, "key_ok": ok,
                                  "user_agent": self.headers.get("User-Agent")}) + "\n")
        return ok

    def do_GET(self):
        if not self._record():
            return self._send(401, {"error": {"code": "unauthenticated", "message": "key"}})
        if self.path == "/v1/repositories":
            return self._send(200, {"data": [{"id": "42", "full_name": "jonathanmoregard/claude-config",
                                              "private": False}], "next_page_token": None})
        if self.path == "/v1/repositories/42/pull-requests/7":
            return self._send(200, {"pull_request": {"number": 7, "state": "open"},
                                    "head_sha": HEAD, "head_changed": False})
        if self.path == "/v1/repositories/42/pull-requests/7/review":
            return self._send(200, {"head_sha": HEAD, "review": REVIEW})
        return self._send(404, {"error": {"code": "not_found", "message": self.path}})

    def do_POST(self):
        global REVIEW
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if not self._record():
            return self._send(401, {"error": {"code": "unauthenticated", "message": "key"}})
        if self.path == "/v1/repositories/42/pull-requests/7/review":
            REVIEW = {"status": "reviewing", "reason": None, "target_commit_sha": HEAD}
            return self._send(202, {"accepted": True, "message": "Review initiated",
                                    "observed_head_sha": HEAD})
        return self._send(404, {"error": {"code": "not_found", "message": self.path}})


ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
