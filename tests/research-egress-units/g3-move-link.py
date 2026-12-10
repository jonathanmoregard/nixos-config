"""g3-harness.sh hook, run in G3's interpreter before G3 (G3_PRE, through
runpy with VM and LINK set): right after G3's snapshot of the six runner
links (its sixth readlink under microvms/), point VM's LINK at a twin of its
runner, a copy naming the same workspace source. Every source read through
the snapshot still agrees, so only G3's end re-read of the links can see it.
"""
import os
import shutil

VM = globals()["VM"]
LINK = globals()["LINK"]
_readlink = os.readlink
_reads = [0]


def _hook(path, *args, **kwargs):
    out = _readlink(path, *args, **kwargs)
    if "/microvms/" in str(path):
        _reads[0] += 1
        if _reads[0] == 6:
            # $G, the harness's case dir: XDG_RUNTIME_DIR is $G/run.
            g = os.environ["XDG_RUNTIME_DIR"][:-len("/run")]
            shutil.copytree(f"{g}/{VM}-{LINK}", f"{g}/{VM}-{LINK}-twin")
            os.symlink(f"{g}/{VM}-{LINK}-twin", f"{g}/microvms/{VM}/.{LINK}")
            os.rename(f"{g}/microvms/{VM}/.{LINK}", f"{g}/microvms/{VM}/{LINK}")
    return out


os.readlink = _hook
