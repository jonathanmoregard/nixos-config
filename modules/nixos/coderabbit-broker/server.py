"""CodeRabbit nudge broker: an MCP server with one tool, request_review(repo, pr).

Runs as the `coderabbit` system user, one instance per connection to a
root-owned socket (./default.nix). The API key is the systemd credential
`coderabbit-key`; it leaves this process only in the API request header and
is scrubbed from every reply.

A request is sent only for an open PR whose current head CodeRabbit has not
reviewed and is not reviewing, by CodeRabbit's own review status, read live on
every call. The broker keeps no record of its requests.
"""
from __future__ import annotations

import argparse
import ipaddress
import os
import re
import sys
from pathlib import Path
from typing import Annotated, Any
from urllib.parse import urlsplit

import httpx
from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError
from pydantic import Field

VERSION = "2.0.0"
# Cloudflare in front of the API refuses generic client agents (error 1010).
USER_AGENT = f"coderabbit-broker/{VERSION}"
TIMEOUT = httpx.Timeout(20.0, connect=10.0)  # per phase: connect, read, write, pool
MAX_REPO_PAGES = 10
_SHA = re.compile(r"[0-9a-f]{40}")
_ID = re.compile(r"[A-Za-z0-9_-]{1,64}")

Repo = Annotated[str, Field(pattern=r"^jonathanmoregard/[A-Za-z0-9._-]{1,100}$",
                            description="jonathanmoregard/<name>")]
PullNumber = Annotated[int, Field(ge=1, le=2**31 - 1)]

# Review status values (docs.coderabbit.ai/api/reference/get-pull-request-review).
_DONE, _RUNNING = "completed", {"starting", "reviewing"}
_OPEN = {"pending", "failed", "unconfirmed"}  # paused or skipped, failed, stalled


def _text(value: object) -> str | None:
    return value if isinstance(value, str) else None


class CodeRabbit:
    """The four documented REST operations the broker uses."""

    def __init__(self, api_url: str, key: str) -> None:
        self.http = httpx.Client(
            base_url=api_url, timeout=TIMEOUT, follow_redirects=False, trust_env=False,
            headers={"x-coderabbitai-api-key": key, "User-Agent": USER_AGENT})

    def _call(self, method: str, path: str, what: str, **kwargs: Any) -> dict[str, Any]:
        reply = self.http.request(method, path, **kwargs)
        try:
            body = reply.json()
        except ValueError:
            body = None
        body = body if isinstance(body, dict) else {}
        if not reply.is_success:
            err = body.get("error") if isinstance(body.get("error"), dict) else {}
            raise ToolError(f"{what} failed: HTTP {reply.status_code} "
                            f"{_text(err.get('code'))}: {_text(err.get('message'))}")
        return body

    def repository_id(self, repo: str) -> str:
        params: dict[str, str] = {}
        for _ in range(MAX_REPO_PAGES):
            page = self._call("GET", "/v1/repositories", "listing repositories", params=params)
            for item in page.get("data") or []:
                if isinstance(item, dict) and str(item.get("full_name")).lower() == repo.lower():
                    rid = str(item.get("id"))
                    if not _ID.fullmatch(rid):
                        raise ToolError(f"CodeRabbit returned a malformed id for {repo}")
                    return rid
            token = _text(page.get("next_page_token"))
            if not token:
                raise ToolError(f"REFUSED: {repo} is not a repository CodeRabbit reviews")
            params = {"page_token": token}
        raise ToolError(f"CodeRabbit's repository listing ran past {MAX_REPO_PAGES} pages")

    def open_head(self, pr_path: str, what: str) -> str:
        body = self._call("GET", pr_path, f"reading {what}")
        pull = body.get("pull_request")
        state = _text(pull.get("state")) if isinstance(pull, dict) else None
        if state != "open":
            raise ToolError(f"REFUSED: {what} is '{state}', not open")
        head = body.get("head_sha")
        if not isinstance(head, str) or not _SHA.fullmatch(head):
            raise ToolError(f"CodeRabbit returned no head commit for {what}")
        return head

    def check_review_status(self, pr_path: str, what: str) -> None:
        """Refuse when CodeRabbit has reviewed the current head or is reviewing it."""
        failed = f"reading CodeRabbit's review status of {what}"
        body = self._call("GET", pr_path + "/review", failed)
        head, review = body.get("head_sha"), body.get("review", False)
        if not isinstance(head, str) or not _SHA.fullmatch(head) or review is False:
            raise ToolError(f"{failed} failed: malformed reply")
        if review is None:
            return  # no observation: nothing shows the head reviewed
        state = _text(review.get("status")) if isinstance(review, dict) else None
        target = review.get("target_commit_sha") if isinstance(review, dict) else None
        if state in _OPEN:
            return
        if state != _DONE and state not in _RUNNING:
            raise ToolError(f"REFUSED: CodeRabbit reported review status '{state}' for {what}, "
                            "which the broker does not know; nothing was requested")
        if not isinstance(target, str) or not _SHA.fullmatch(target):
            raise ToolError(f"REFUSED: CodeRabbit's {state} review of {what} names no commit")
        if target != head:
            return  # a review of an older commit: the head is unreviewed
        if state == _DONE:
            raise ToolError(f"REFUSED: CodeRabbit already reviewed {what} head {head}; "
                            "it takes a new commit to request another")
        raise ToolError(f"REFUSED: CodeRabbit's review of {what} head {head} is in "
                        f"progress ({state}); wait for it")

    def request_review(self, repo: str, pr: int) -> dict[str, Any]:
        what = f"{repo}#{pr}"
        pr_path = f"/v1/repositories/{self.repository_id(repo)}/pull-requests/{pr}"
        self.open_head(pr_path, what)
        self.check_review_status(pr_path, what)
        body = self._call("POST", pr_path + "/review", "requesting the review", json={})
        if body.get("accepted") is not True:
            raise ToolError(f"CodeRabbit did not accept the review request for {what}: "
                            f"{_text(body.get('message'))}")
        return {"status": 202, "accepted": True, "message": _text(body.get("message")),
                "head_sha": _text(body.get("observed_head_sha"))}


def build(api_url: str, key_file: Path) -> MCPServer:
    server = MCPServer("coderabbit-broker", version=VERSION)

    @server.tool()
    def request_review(repo: Repo, pr: PullNumber) -> dict[str, Any]:
        """Ask CodeRabbit to review the current head of an open PR in a
        jonathanmoregard repository. Refused when CodeRabbit already reviewed
        that head or is reviewing it."""
        try:
            key = key_file.read_text().strip()
        except OSError:
            key = ""
        if not key:
            raise ToolError("the CodeRabbit API key is unavailable on this host")

        def scrub(value: object) -> object:
            return value.replace(key, "[REDACTED]") if isinstance(value, str) else value

        try:
            reply = CodeRabbit(api_url, key).request_review(repo, pr)
        except ToolError as exc:
            raise ToolError(str(scrub(str(exc)))) from None
        except httpx.HTTPError as exc:  # its text can carry the request; the type cannot
            raise ToolError(f"CodeRabbit API unreachable: {type(exc).__name__}") from None
        return {name: scrub(value) for name, value in reply.items()}

    return server


def api_url(value: str) -> str:
    """https://, or plain http:// to a loopback address literal (a local fake)."""
    url = urlsplit(value)
    try:
        loopback = ipaddress.ip_address(url.hostname or "").is_loopback
    except ValueError:  # a name, not an address literal
        loopback = False
    if (url.scheme == "https" and url.hostname) or (url.scheme == "http" and loopback):
        return value
    raise argparse.ArgumentTypeError("must be https://, or http:// to a loopback address")


def main() -> None:
    parser = argparse.ArgumentParser(prog="coderabbit-broker")
    parser.add_argument("--api-url", type=api_url, required=True)
    args = parser.parse_args()
    credentials = os.environ.get("CREDENTIALS_DIRECTORY")
    if not credentials:
        sys.exit("coderabbit-broker: run as a systemd unit with LoadCredential=coderabbit-key:…")
    build(args.api_url, Path(credentials) / "coderabbit-key").run()


if __name__ == "__main__":
    main()
