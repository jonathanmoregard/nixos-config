"""Power control of a lane test node that plays a microVM (agent / scraper).

The host node's microvm@<vm> ExecStart/ExecStop (vmctl.py) write a request
to the shared 9p directory /var/lib/lane-nodectl; this daemon carries it out:

  agent    stop:  sshd down, every `agent` process killed (a power-off);
           start: bind the source the runner shares at /workspace, then
                  sshd.
  scraper  stop:  scraper-http down;
           start: bind the source the runner shares at /workspace, then
                  scraper-http, so it loads that code.

The source comes with the request (vmctl.py reads it off the runner being
started), so a guest runs exactly the store path microvm.nix would hand
virtiofsd.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time

D = "/var/lib/lane-nodectl"


def log(msg: str) -> None:
    print(f"lane-nodectl: {msg}", flush=True)


def sh(*argv: str, check: bool = True) -> int:
    log("run " + " ".join(argv))
    rc = subprocess.run(argv).returncode
    if check and rc != 0:
        raise RuntimeError(f"{argv[0]} rc={rc}")
    return rc


def mount_src(src: str, target: str) -> None:
    """Bind `src` read-only at `target`, replacing whatever was there."""
    os.makedirs(target, exist_ok=True)
    for _ in range(8):  # an earlier boot's bind, possibly stacked
        if not os.path.ismount(target):
            break
        sh("umount", "-l", target, check=False)
    sh("mount", "--bind", src, target)
    sh("mount", "-o", "remount,bind,ro", target)


def converge(role: str, op: str, src: str | None) -> None:
    unit = "sshd.service" if role == "agent" else "scraper-http.service"
    if op == "stop":
        # A stop that failed is answered `failed`, never `down`: the host
        # would go on as if the guest were off.
        sh("systemctl", "stop", unit)
        if role == "agent":
            # pkill: 1 is "no agent process left" (fine), above it an error.
            if sh("pkill", "-KILL", "-u", "agent", check=False) > 1:
                raise RuntimeError("pkill -u agent failed")
            sh("loginctl", "terminate-user", "agent", check=False)  # rc 1: no session left
        return
    if not src:
        raise RuntimeError("start without a workspace source")
    mount_src(src, "/workspace")
    sh("systemctl", "restart", unit)


def main() -> None:
    role = sys.argv[1]
    last = None
    while True:
        try:
            with open(os.path.join(D, "want")) as f:
                want = json.load(f)
        except (OSError, ValueError):
            want = None
        if want and want.get("seq") != last:
            last = want["seq"]
            log(f"request {want}")
            state = "up" if want["op"] == "start" else "down"
            try:
                converge(role, want["op"], want.get("src"))
            except Exception as e:
                state = f"failed {type(e).__name__}: {e}"
            have = {"seq": last, "state": state}
            tmp = os.path.join(D, ".have.tmp")
            with open(tmp, "w") as f:
                json.dump(have, f)
            os.replace(tmp, os.path.join(D, "have"))
            log(f"answered {have}")
        time.sleep(0.3)


if __name__ == "__main__":
    main()
