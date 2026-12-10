"""Power control of a lane test node that plays a microVM (agent / scraper).

The host node's microvm@<vm> ExecStart/ExecStop (vmctl.py) write a request
to the shared 9p directory /var/lib/lane-nodectl; this daemon carries it out:

  agent    stop:  sshd down, every `agent` process killed (a power-off: an
                  undrained restart kills in-flight calls, as in prod);
           start: mount the source the host's `current` runner shares
                  at /workspace, switch into the specialisation of the
                  host phase's era (the guest that runner would boot),
                  then sshd.
  scraper  stop:  scraper-http and sshd down;
           start: mount the scraper/ source the host's `current` runner
                  shares at /workspace/scraper (the scraper guest is
                  otherwise the same in every phase), then both up again,
                  so scraper-http loads it.

The source comes with the request (vmctl.py reads it off the runner being
started), so a guest sees new code only when it "boots", i.e. at its roll,
and exactly the store path microvm.nix would hand virtiofsd.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time

D = "/var/lib/lane-nodectl"
PHASE = "/run/lane-node/phase"
ERA = "/run/lane-node/era"


def log(msg: str) -> None:
    print(f"lane-nodectl: {msg}", flush=True)


def sh(*argv: str, check: bool = True) -> int:
    log("run " + " ".join(argv))
    rc = subprocess.run(argv).returncode
    if check and rc != 0:
        raise RuntimeError(f"{argv[0]} rc={rc}")
    return rc


def read(path: str) -> str:
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return "parent"


def phase() -> str:
    return read(PHASE)


def write(path: str, value: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(value + "\n")


def mount_src(src: str, target: str) -> None:
    """Bind `src` read-only at `target`, replacing whatever was there."""
    os.makedirs(target, exist_ok=True)
    for _ in range(8):  # an earlier boot's bind, possibly stacked
        if not os.path.ismount(target):
            break
        sh("umount", "-l", target, check=False)
    sh("mount", "--bind", src, target)
    sh("mount", "-o", "remount,bind,ro", target)


def converge(role: str, op: str, want: str, src: str | None) -> None:
    if role == "agent":
        if op == "stop":
            # A stop that failed is answered `failed`, never `down`: the
            # host would go on as if the guest were off.
            sh("systemctl", "stop", "sshd.service")
            # pkill: 1 is "no agent process left" (fine), above it an error.
            if sh("pkill", "-KILL", "-u", "agent", check=False) > 1:
                raise RuntimeError("pkill -u agent failed")
            sh("loginctl", "terminate-user", "agent", check=False)  # rc 1: no session left
            return
        if not src:
            raise RuntimeError("start without a workspace source")
        mount_src(src, "/workspace")
        era = want.split("-")[0]  # <era>-<code>, or base
        if read(ERA) != era:
            sh(f"/run/booted-system/specialisation/{era}/bin/switch-to-configuration", "test")
            write(ERA, era)
        write(PHASE, want)
        # A booted guest without the scraper-token share has no /etc/scraper
        # at all; the switch leaves the unmounted mount point behind.
        if os.path.isdir("/etc/scraper") and not os.path.ismount("/etc/scraper"):
            try:
                os.rmdir("/etc/scraper")
            except OSError:
                pass  # arftl-allow: swallowed-exception (best-effort tidy of an empty mount point)
        sh("systemctl", "start", "sshd.service")
    else:
        if op == "stop":
            sh("systemctl", "stop", "scraper-http.service", "sshd.service")
            return
        if not src:
            raise RuntimeError("start without a workspace source")
        mount_src(src, "/workspace/scraper")
        write(PHASE, want)
        sh("systemctl", "start", "scraper-http.service", "sshd.service")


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
                converge(role, want["op"], want["phase"], want.get("src"))
            except Exception as e:
                state = f"failed {type(e).__name__}: {e}"
            have = {"seq": last, "state": state, "phase": phase()}
            tmp = os.path.join(D, ".have.tmp")
            with open(tmp, "w") as f:
                json.dump(have, f)
            os.replace(tmp, os.path.join(D, "have"))
            log(f"answered {have}")
        time.sleep(0.3)


if __name__ == "__main__":
    main()
