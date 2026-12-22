#!/usr/bin/env python3
"""Mutation check for the cache-publisher gates. Run by hand, not by CI.

Each mutation breaks a security gate in a copy of scripts/cache-publisher.py;
the unit suite run against that copy must fail.

    python3 -I tests/cache-publisher/mutate.py

Exits 0 only if every mutation was killed; non-zero lists the survivors.

Not a nix check: mutations are exact source strings, so a refactor of the lines
they quote reports ANCHOR MISSING, which in CI would fail unrelated edits.
ANCHOR MISSING counts as a survivor, since a stale anchor tests nothing: update
the anchor to the gate's new shape, do not delete the entry.
"""
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
SRC = os.path.join(REPO, "scripts", "cache-publisher.py")
TEST = os.path.join(HERE, "test_publisher.py")

# name -> (exact source to find, what to replace it with)
MUTATIONS = {
    # Gate (a): only public repos are published.
    "visibility gate dropped": (
        '        return d.get("private") is False and d.get("visibility") == "public"',
        '        return d.get("private") is False'),
    # Gate (f): the pre-upload recheck must re-ask GitHub, never trust the
    # preliminary cache, or a repo that went private between scan and push
    # would still be published.
    "final recheck consults the cache": (
        """            if not self.repo_public(o, r):
                raise Skip(f"lock input {o}/{r} stopped being public before upload")""",
        """            if not self.input_public(o, r):
                raise Skip(f"lock input {o}/{r} stopped being public before upload")"""),
    "lock input rev never checked": (
        "            self.input_rev_public(owner, repo, rev)",
        "            pass"),
    # Gate (d): a pushed path must come from the audited derivation, and
    # "not built yet" must never be reported as "rejected".
    "drv lookup absolute-only": (
        """        e = d.get(drv)
        if not isinstance(e, dict):
            e = d.get(os.path.basename(drv))""",
        "        e = d.get(drv)"),
    "output paths not normalised": (
        '        outs = [store_path(o["path"]) for o in (e.get("outputs") or {}).values()',
        '        outs = [o["path"] for o in (e.get("outputs") or {}).values()'),
    "drvPath shape check removed": (
        """        if not DRV_PATH_RE.match(drv):
            raise Skip(f"drvPath {drv!r} is not a store derivation path")""",
        "        pass"),
    "size branch retires unbuilt siblings": (
        "                    keep = []\n        return keep, incomplete",
        "                    return [], False\n        return keep, incomplete"),
    "incomplete treated as finished": (
        "        if incomplete:\n            return Outcome(INCOMPLETE, pushed,",
        "        if False:\n            return Outcome(INCOMPLETE, pushed,"),
    # Queue mechanics: one entry must never be able to wedge or starve the
    # queue, and nothing unexpected may retire a sha.
    "unexpected exception publishes nothing but retires": (
        '            return Outcome(RETRY, [], f"unexpected {type(e).__name__}: {e}")',
        '            return Outcome(FINISHED, [], f"unexpected {type(e).__name__}: {e}")'),
    "retry transition skips the attempt count": (
        '            st["tries"] += 1\n            retire = world.now()',
        '            retire = world.now()'),
    "rate limit never expires": (
        '            retire = world.now() - st["first"] > cfg["expire"]',
        '            retire = False if o.halt else world.now() - st["first"] > cfg["expire"]'),
    "input cache not persisted": (
        "    pub = Publisher(cfg, world, log, input_cache=icache)",
        "    pub = Publisher(cfg, world, log)"),
    # Transient classification: a needle missing from TRANSIENT turns a
    # network blip into a permanent retirement, silently.
    "git fetch failure no longer transient": (
        '             "failed to fetch git repository")',
        '             )'),
}


def main():
    with open(SRC) as f:
        base = f.read()
    survived = []
    with tempfile.TemporaryDirectory() as tmp:
        mutant = os.path.join(tmp, "cache-publisher.py")
        for name, (old, new) in MUTATIONS.items():
            if old not in base:
                print(f"  !! ANCHOR MISSING  {name}")
                survived.append(f"{name} (anchor missing)")
                continue
            with open(mutant, "w") as f:
                f.write(base.replace(old, new, 1))
            p = subprocess.run([sys.executable, "-I", TEST], capture_output=True, text=True,
                               env=dict(os.environ, CACHE_PUBLISHER_SRC=mutant))
            killed = p.returncode != 0
            print(f"  {'KILLED  ' if killed else 'SURVIVED'}  {name}")
            if not killed:
                survived.append(name)
    print()
    if survived:
        print(f"survivors ({len(survived)}/{len(MUTATIONS)}):")
        for s in survived:
            print(f"  - {s}")
        return 1
    print(f"all {len(MUTATIONS)} mutations killed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
