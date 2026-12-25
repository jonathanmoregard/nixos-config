"""initialize + tools/list against an MCP stdio binary; prints tool names as JSON."""
import json
import subprocess
import sys
import threading

argv = sys.argv[1:]
p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
timer = threading.Timer(30, p.kill)
timer.start()


def send(msg):
    p.stdin.write(json.dumps(msg) + "\n")
    p.stdin.flush()


def recv(want_id):
    for line in p.stdout:
        msg = json.loads(line)
        if msg.get("id") == want_id:
            return msg
    raise SystemExit(f"EOF before id {want_id}; stderr:\n{p.stderr.read()}")


send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
    "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "smoke", "version": "0"}}})
init = recv(1)
send({"jsonrpc": "2.0", "method": "notifications/initialized"})
send({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
tools = recv(2)
p.stdin.close()
try:
    p.wait(timeout=10)
except subprocess.TimeoutExpired:
    p.kill()
timer.cancel()
err = p.stderr.read()
report = {
    "server": init.get("result", {}).get("serverInfo"),
    "init_error": init.get("error"),
    "tools": [t["name"] for t in tools.get("result", {}).get("tools", [])],
    "list_error": tools.get("error"),
    "exit": p.returncode,
    "stderr": err[-600:],
}
print(json.dumps(report))
if report["init_error"] or report["list_error"] or not report["tools"]:
    sys.exit(1)
