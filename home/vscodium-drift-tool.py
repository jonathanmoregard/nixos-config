"""VSCodium settings drift: the pre-merge recorder and the hourly report.

Both share one leaf-diff so they never disagree about what counts as drift.

home-manager's mutableUserSettings merges declared over live with jq `*`, so a
UI change to a declared key is silently reverted on deploy; `record` captures
it before the merge. Undeclared live keys survive and are reported as the
promotion queue. The live file is never moved, rewritten or deleted, even when
it does not parse.
"""

from __future__ import annotations

import argparse
import datetime
import json
import os
import sys

try:
    import json5
except ModuleNotFoundError:  # pragma: no cover - packaging error only
    json5 = None

# Bounded so a user who edits settings in the UI for years cannot grow
# this without limit; oldest first_seen is dropped.
MAX_RECORDED_OVERRIDES = 200

# Leaf paths whose declared value is a /nix/store path, or which an
# extension rewrites on its own schedule. Reporting these would fire on
# every rebuild without anything having drifted.
IGNORED_PREFIXES = (
    # Only the one claudeCode key that is a store path: the rest of the subtree
    # holds the extension's permission settings, which must be reported.
    "claudeCode.claudeProcessWrapper",
    "rust-analyzer.server.path",
    "nix.serverPath",
)

# Leaf paths where a wrong value removes a guard rather than changing an
# appearance. The merge reverts declared ones; this flags undeclared ones, and
# prefix matching covers keys that do not exist yet.
SENSITIVE_PREFIXES = (
    "security.",
    "task.allowAutomaticTasks",
    "extensions.autoUpdate",
    "extensions.autoCheckUpdates",
    "extensions.supportUntrustedWorkspaces",
    "git.allowNoVerifyCommit",
    "git.confirmNoVerifyCommit",
    "git.allowForcePush",
    "git.confirmForcePush",
    "http.proxy",
    "telemetry.",
    # Auto-approving an agent's tool calls. The whole `chat.tools.` subtree:
    # the editor has several autoApprove keys there and has renamed them
    # before.
    "chat.tools.",
    # The Claude Code extension's permission settings; environmentVariables
    # sets the spawned claude process's env.
    "claudeCode.allowDangerouslySkipPermissions",
    "claudeCode.initialPermissionMode",
    "claudeCode.environmentVariables",
)


class SettingsUnparseable(Exception):
    """The live file's content is bad, as opposed to a fault in this tool."""


def render_path(parts: list[str]) -> str:
    """Arrow-join a leaf path: setting keys contain dots of their own."""
    return " -> ".join(parts)


def canonical(path: str) -> str:
    """Dotted form of a rendered path, which the prefix lists match against.

    A nested spelling such as {"security": {"workspace.trust.enabled": false}}
    renders as `security -> workspace.trust.enabled` and would not match
    `security.` otherwise.
    """
    return path.replace(" -> ", ".")


def is_ignored(parts: list[str]) -> bool:
    return canonical(render_path(parts)).startswith(IGNORED_PREFIXES)


def is_ignored_path(path: str) -> bool:
    """is_ignored for an already-rendered leaf path."""
    return canonical(path).startswith(IGNORED_PREFIXES)


def is_sensitive(path: str) -> bool:
    return canonical(path).startswith(SENSITIVE_PREFIXES)


def flatten_leaves(value, parts: list[str] | None = None) -> dict:
    """Every leaf of a settings object, keyed by its rendered path.

    Not diff(value, {}): that stops at the first level and returns whole
    subtrees, so a nested promotion would never retire its override record.
    """
    parts = parts or []
    if isinstance(value, dict) and value:
        out: dict = {}
        for key, child in value.items():
            out.update(flatten_leaves(child, parts + [key]))
        return out
    return {render_path(parts): value}


def diff(live: dict, declared: dict, parts: list[str] | None = None) -> list[dict]:
    """Classify every leaf where live and declared disagree.

    Dicts on both sides recurse, like the merge; arrays are leaves, as jq `*`
    replaces them wholesale.

    kind:
      undeclared: live has it, declared does not. Survives the merge.
      overridden: both have it and they differ. About to be reverted.

    A declared key deleted in the UI is not detected: absent and never
    written look the same on disk, and the merge re-asserts it anyway.
    """
    parts = parts or []
    out: list[dict] = []

    for key, live_value in live.items():
        here = parts + [key]
        if is_ignored(here):
            continue
        if key not in declared:
            out.append({"path": render_path(here), "kind": "undeclared",
                        "value": live_value, "parts": here})
            continue
        declared_value = declared[key]
        if isinstance(live_value, dict) and isinstance(declared_value, dict):
            out.extend(diff(live_value, declared_value, here))
        elif live_value != declared_value:
            out.append({"path": render_path(here), "kind": "overridden",
                        "value": live_value, "declared": declared_value})

    return out


def load_declared(path: str) -> dict:
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def load_live(path: str) -> dict:
    """Parse the live file as JSON5: the Settings UI keeps JSONC comments.

    An empty or whitespace-only file is `{}`, what VSCodium leaves after a
    reset.
    """
    if json5 is None:
        raise RuntimeError("json5 module missing from the tool's closure")
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    if not text.strip():
        return {}
    try:
        parsed = json5.loads(text)
    except Exception as exc:  # noqa: BLE001 - json5 raises several types
        raise SettingsUnparseable(str(exc)) from exc
    if not isinstance(parsed, dict):
        raise SettingsUnparseable("settings.json did not parse to an object")
    return parsed


def now() -> str:
    return datetime.datetime.now(datetime.timezone.utc).isoformat(
        timespec="seconds"
    )


def state_paths(state_dir: str) -> dict[str, str]:
    return {
        "overridden": os.path.join(state_dir, "overridden.json"),
        "unparseable": os.path.join(state_dir, "unparseable.json"),
        "internal_error": os.path.join(state_dir, "internal-error.json"),
        # Written by the activation entry, not by this tool: the merge
        # itself failing is a condition only its caller observes.
        "merge_failed": os.path.join(state_dir, "merge-failed.json"),
    }


def read_json_dict(path: str) -> dict:
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def write_json(path: str, payload) -> None:
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    tmp = f"{path}.tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, indent=2, sort_keys=True)
        handle.write("\n")
    os.replace(tmp, path)


def drop_marker(path: str) -> None:
    if os.path.exists(path):
        os.remove(path)


def cmd_record(args) -> int:
    """Never fails: activation runs this, and a failed activation poisons
    the deploy SHA, so internal errors are recorded for the report."""
    paths = state_paths(args.state_dir)
    try:
        rc = _record(args, paths)
    except Exception as exc:  # noqa: BLE001 - deliberately total
        try:
            write_json(paths["internal_error"], {
                "failed_at": now(),
                "error": f"{type(exc).__name__}: {exc}",
            })
        except OSError:
            pass
        print(
            f"vscodium-drift: recorder failed ({type(exc).__name__}: {exc}); "
            f"{args.live} left untouched.",
            file=sys.stderr,
        )
        return 0
    drop_marker(paths["internal_error"])
    return rc


def _record(args, paths) -> int:
    if not os.path.exists(args.live):
        # Nothing live yet: the merge writes the declared set itself.
        drop_marker(paths["unparseable"])
        return 0

    declared = load_declared(args.declared)

    try:
        live = load_live(args.live)
    except SettingsUnparseable as exc:
        write_json(paths["unparseable"], {
            "seen_at": now(),
            "path": args.live,
            "reason": str(exc),
        })
        print(
            f"vscodium-drift: {args.live} does not parse ({exc}); left in "
            "place, nothing recorded this activation.",
            file=sys.stderr,
        )
        return 0

    drop_marker(paths["unparseable"])

    recorded = read_json_dict(paths["overridden"])
    stamp = now()

    for entry in diff(live, declared):
        if entry["kind"] == "undeclared":
            continue
        path = entry["path"]
        discarded = entry.get("value", "<absent>")
        existing = recorded.get(path)
        if existing and existing.get("discarded") == discarded:
            existing["last_seen"] = stamp
            existing["count"] = existing.get("count", 1) + 1
        else:
            recorded[path] = {
                "first_seen": stamp,
                "last_seen": stamp,
                "count": 1,
                "kind": entry["kind"],
                "discarded": discarded,
            }

    # Retirement: once the declared value equals what was discarded, the
    # setting was promoted into home/vscodium.nix and the record is done.
    flat_declared = flatten_leaves(declared)
    for path in list(recorded):
        if path in flat_declared and flat_declared[path] == recorded[path]["discarded"]:
            del recorded[path]

    if len(recorded) > MAX_RECORDED_OVERRIDES:
        oldest = sorted(recorded, key=lambda k: recorded[k]["first_seen"])
        for path in oldest[: len(recorded) - MAX_RECORDED_OVERRIDES]:
            del recorded[path]

    write_json(paths["overridden"], recorded)
    return 0


def finding(heading: str, details: str) -> str:
    return f"## {heading}\n\n~~~text\n{details}\n~~~\n\n"


def cmd_report(args) -> int:
    paths = state_paths(args.state_dir)
    findings: list[str] = []

    merge_failed = read_json_dict(paths["merge_failed"])
    if merge_failed:
        findings.append(finding(
            "VSCodium settings merge failed at activation",
            f"at:    {merge_failed.get('failed_at', '?')}\n"
            f"status: {merge_failed.get('status', '?')}\n\n"
            "Declared settings were NOT applied and the live file was left "
            "as it was. Inspect: journalctl --user -u "
            "home-manager-$USER.service",
        ))

    unparseable = read_json_dict(paths["unparseable"])
    if unparseable:
        findings.append(finding(
            "VSCodium settings file does not parse",
            f"path:   {unparseable.get('path', '?')}\n"
            f"at:     {unparseable.get('seen_at', '?')}\n"
            f"reason: {unparseable.get('reason', '?')}\n\n"
            "The file was left in place. Fix the syntax; until then no "
            "override is recorded and the merge cannot apply.",
        ))

    internal = read_json_dict(paths["internal_error"])
    if internal:
        findings.append(finding(
            "VSCodium drift recorder failed during activation",
            f"at:    {internal.get('failed_at', '?')}\n"
            f"error: {internal.get('error', '?')}\n\n"
            "Settings were left untouched, so nothing was lost — but no "
            "override was recorded this activation.",
        ))

    if os.path.exists(args.live) and os.path.exists(args.declared):
        try:
            live = load_live(args.live)
            declared = load_declared(args.declared)
        except SettingsUnparseable as exc:
            # The unparseable marker is written only at activation, so a file
            # broken since the last deploy is reported here. Not recorded:
            # activation state is not the hourly probe's to write.
            if not unparseable:
                findings.append(finding(
                    "VSCodium settings file does not parse",
                    f"path:   {args.live}\n"
                    f"at:     {now()}\n"
                    f"reason: {exc}\n\n"
                    "Seen by the hourly check, not at activation: the file "
                    "parsed when it was last deployed and does not now. The "
                    "file was left in place. Fix the syntax; until then no "
                    "override is recorded and the merge cannot apply.",
                ))
        except Exception as exc:  # noqa: BLE001
            findings.append(finding(
                "VSCodium settings could not be compared",
                f"{args.live}: {type(exc).__name__}: {exc}",
            ))
        else:
            # An undeclared subtree arrives as one dict entry (diff recurses
            # only where both sides have the key), so it is expanded to leaves
            # first: {"security": {...}} would otherwise be one cosmetic
            # candidate named `security`.
            undeclared: list[str] = []
            for entry in diff(live, declared):
                if entry["kind"] != "undeclared":
                    continue
                value = entry["value"]
                if isinstance(value, dict) and value:
                    undeclared.extend(
                        leaf for leaf in flatten_leaves(value, entry["parts"])
                        if not is_ignored_path(leaf)
                    )
                else:
                    undeclared.append(entry["path"])
            sensitive = sorted(p for p in undeclared if is_sensitive(p))
            ordinary = sorted(p for p in undeclared if not is_sensitive(p))
            if sensitive:
                findings.append(finding(
                    "VSCodium security settings live but not declared",
                    "\n".join(sensitive)
                    + "\n\nSet live, and the merge PRESERVES them, so they "
                    "outlast reboot and deploy. Keys under these prefixes "
                    "decide what is allowed to run or what gets verified, not "
                    "how the editor looks. Declare them in home/vscodium.nix "
                    "so the declared value wins every deploy, or clear them "
                    "in the UI.",
                ))
            if ordinary:
                findings.append(finding(
                    "VSCodium settings live but not declared",
                    "\n".join(ordinary)
                    + "\n\nThese survive reboot and deploy but not a fresh "
                    "install. Promote by adding to home/vscodium.nix in "
                    "nixos-config; the finding clears once declared.",
                ))

    recorded = read_json_dict(paths["overridden"])
    if recorded:
        lines = [
            f"{path}  ({entry.get('kind', '?')}, discarded "
            f"{entry.get('count', 1)}x, first {entry.get('first_seen', '?')})"
            for path, entry in sorted(recorded.items())
        ]
        findings.append(finding(
            "VSCodium settings overwritten by the declared config",
            "\n".join(lines)
            + "\n\nChanged live and reverted at activation because "
            "home/vscodium.nix declares them and declared wins. Change the "
            "declaration in nixos-config, or stop editing them in the UI.",
        ))

    if args.out:
        os.makedirs(os.path.dirname(args.out) or ".", exist_ok=True)
        with open(args.out, "w", encoding="utf-8") as handle:
            handle.write("".join(findings))

    print(len(findings))
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="vscodium-drift-tool")
    sub = parser.add_subparsers(dest="command", required=True)

    for name, handler in (("record", cmd_record), ("report", cmd_report)):
        child = sub.add_parser(name)
        child.add_argument("--live", required=True)
        child.add_argument("--declared", required=True)
        child.add_argument("--state-dir", required=True)
        if name == "report":
            child.add_argument("--out")
        child.set_defaults(handler=handler)

    args = parser.parse_args(argv)
    return args.handler(args)


if __name__ == "__main__":
    sys.exit(main())
