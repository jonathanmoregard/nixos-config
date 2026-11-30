# kitty-scripts: runtime-invocation harness for the kitty session
# save/restore SCRIPTS (home/kitty.nix). Not a VM lane — it boots
# nothing, drives the real derivations with fixture snapshots, and runs
# in seconds. The VM lane (tests/kitty.nix) proves the topology comes
# back under a real X session; this one proves the file formats and the
# arithmetic that lane cannot see.
#
# Reproduces the 2026-09-04 incident chain, one phase per link:
#
#   A. emit_stub wrote the restore notice into /tmp/kitty-stub-session
#      with shlex.quote, which PRESERVES real newlines. A kitty session
#      file is LINE-ORIENTED (kitty/session.py: `for line in
#      raw.splitlines()`), so a claude pane 0 carrying a real notice
#      turned one `launch` directive into 75 lines. kitty then failed
#      the unterminated launch and opened a `kitten __show_error__`
#      window instead of the user's claude.
#   B. The notice is a private state file and only an unsent constant
#      pickup draft reaches the TUI after SessionStart target preflight.
#   C. That extra error window then shifted kitty-pane-add's 2x2 grid
#      dispatch by one step (count started at 2, not 1), so every
#      restored pane stacked into one column.
#   D. The 60s save timer then overwrote the good 6-pane snapshot with
#      the degraded one, three relaunches running, and the good state
#      became unrecoverable.
#
# Run: nix build .#checks.x86_64-linux.kitty-scripts -L
{ pkgs, hmPackages, deployedZshrc, deployedZshenv }:

let
  lib = pkgs.lib;

  # Drift gate: the scripts under test are the ones the primary host actually
  # installs, pulled out of home-manager's package set by name. A
  # rename in home/kitty.nix fails this lookup at eval time rather
  # than silently testing nothing.
  pick = name:
    lib.findFirst (p: (p.name or "") == name)
      (throw ("tests/kitty-scripts.nix: no package named '" + name
              + "' in home-manager's home.packages"))
      hmPackages;

  underTest = pkgs.buildEnv {
    name = "kitty-scripts-under-test";
    paths = map pick [
      "kitty-restore-session"
      "kitty-pane-add"
      "kitty-session-convert"
      "kitty-session-enrich"
      "kitty-session-commit"
      "kitty-session-save"
      "kitty-panes-reflow"
      "claude-kitty-pane-record"
      # The session-restoring `kitty` wrapper itself, so the stub path
      # it READS can be checked against the one the writer emits.
      "kitty-with-session"
    ];
  };

  # Fixture builder. Python rather than heredoc'd JSON so the encoded
  # project-dir name (which mirrors maybe_resume_claude's own
  # re.sub("[^a-zA-Z0-9]", "-", cwd)) is derived, not transcribed.
  mkFixtures = pkgs.writeText "kitty-scripts-fixtures.py" ''
    import json
    import os
    import re
    import sys

    root = sys.argv[1]
    claude_bin = sys.argv[2]

    work = os.path.join(root, "work")
    home = os.path.join(root, "home")
    cache = os.path.join(home, ".cache")
    sess = os.path.join(cache, "kitty-session")
    os.makedirs(work, exist_ok=True)
    os.makedirs(sess, exist_ok=True)

    sid = "11111111-2222-3333-4444-555555555555"
    enc = re.sub(r"[^a-zA-Z0-9]", "-", work)
    proj = os.path.join(home, ".claude", "projects", enc)
    os.makedirs(os.path.join(proj, sid, "subagents"), exist_ok=True)
    with open(os.path.join(proj, sid + ".jsonl"), "w") as fh:
        fh.write(json.dumps({"type": "user"}) + "\n")

    # A subagent cut off mid-run with six edit-tool calls. This is what
    # makes restore_notice multi-line: the orphan block, one line per
    # edited file. Without it the notice is a single paragraph and the
    # bug hides.
    agent = os.path.join(proj, sid, "subagents", "agent-fixture.jsonl")
    with open(agent, "w") as fh:
        for i in range(6):
            fh.write(json.dumps({
                "type": "assistant",
                "message": {"content": [{
                    "type": "tool_use",
                    "name": "Edit",
                    "input": {"file_path": "/work/file-%d.txt" % i},
                }]},
            }) + "\n")
        fh.write(json.dumps({
            "type": "assistant",
            "cwd": work,
            "gitBranch": "feat/fixture",
            "message": {"stop_reason": None, "content": []},
        }) + "\n")

    claude = os.path.join(claude_bin, "claude")
    snap = [{"tabs": [{"layout": "splits", "windows": [
        {
            "id": 1,
            "cwd": work,
            "title": "claude pane",
            "cmdline": [claude],
            "foreground_processes": [{"cmdline": [claude]}],
            "claude_session_id": sid,
        },
        {
            "id": 2,
            "cwd": work,
            "title": "shell pane",
            "cmdline": ["/bin/sh"],
            "foreground_processes": [{"cmdline": ["/bin/sh"]}],
        },
        # A second claude pane, so the restore path's panes-1..N loop
        # has a claude in it and phase F can watch how it is launched.
        # Its sid is already claimed by pane 0, so the collision guard
        # leaves it a bare `claude` -- still a claude pane, and it must
        # still land in claude-egress.slice.
        {
            "id": 3,
            "cwd": work,
            "title": "second claude pane",
            "cmdline": [claude],
            "foreground_processes": [{"cmdline": [claude]}],
        },
    ]}]}]
    with open(os.path.join(sess, "snapshot.json"), "w") as fh:
        json.dump(snap, fh)
    sys.stdout.write(sid)
  '';

  # Count a session file's directives the way kitty's own parser does.
  #
  # kitty/session.py:249 is `for line in raw.splitlines()`, so the
  # parser's notion of a line break IS str.splitlines()'s: it breaks on
  # ten code points, not just \n. `wc -l` sees only \n and therefore
  # cannot see U+0085, U+2028/9 or \x1c-\x1e — which is exactly how a
  # sanitiser that misses one of them passes a wc -l assertion while
  # kitty still mis-parses the file into extra windows.
  mkLineCheck = pkgs.writeText "kitty-scripts-linecheck.py" ''
    import sys

    path = sys.argv[1]
    want = int(sys.argv[2])
    with open(path, encoding="utf-8", errors="replace") as fh:
        raw = fh.read()
    lines = [ln for ln in raw.splitlines() if ln.strip()]
    sys.stdout.write(
        "%s: wc -l says %d, str.splitlines() says %d\n"
        % (path, raw.count("\n"), len(lines))
    )
    for ln in lines:
        sys.stdout.write("  " + repr(ln) + "\n")
    if len(lines) != want:
        sys.stderr.write(
            "FAIL: kitty parses %s as %d session-file directive(s), want "
            "%d. A value carrying a line break str.splitlines() honours "
            "turns one `launch` into several lines, and kitty answers "
            "with `kitten __show_error__` instead of the user's pane.\n"
            % (path, len(lines), want)
        )
        sys.exit(1)
  '';

  # Become pane 0 exactly the way kitty does: shlex-split the stub's
  # single `launch` line the same way kitty/session.py does, take the
  # argv from the executable that precedes --exec-pane0, and execvp it.
  #
  # execvp, not subprocess: the process under test then IS this process,
  # so a `timeout` around the harness's python kills the thing that is
  # looping instead of orphaning it.
  mkStubExec = pkgs.writeText "kitty-scripts-stub-exec.py" ''
    import os
    import shlex
    import sys

    toks = shlex.split(open(sys.argv[1]).read())
    if "--exec-pane0" not in toks:
        sys.stderr.write(
            "stub line has no --exec-pane0 launcher: %r\n" % (toks,)
        )
        sys.exit(2)
    # Model the part of kitty's session parser that installs `--env`
    # assignments on the launched pane. The restore bootstrap treats these
    # as untrusted claims and validates them against its private manifest.
    for i, tok in enumerate(toks[:-1]):
        if tok == "--env":
            name, value = toks[i + 1].split("=", 1)
            os.environ[name] = value
    argv = toks[toks.index("--exec-pane0") - 1:]
    sys.stderr.write("stub argv: %r\n" % (argv,))
    os.execvp(argv[0], argv)
  '';

  # The same argv as JSON, so an assertion can inspect what kitty will
  # record as pane 0's `window.cmdline` after the restore.
  mkStubArgv = pkgs.writeText "kitty-scripts-stub-argv.py" ''
    import json
    import shlex
    import sys

    toks = shlex.split(open(sys.argv[1]).read())
    if "--exec-pane0" not in toks:
        json.dump([], sys.stdout)
    else:
        json.dump(toks[toks.index("--exec-pane0") - 1:], sys.stdout)
  '';

  # One snapshot per code point str.splitlines() treats as a line
  # break, plus one carrying all of them at once. Each puts the
  # character everywhere a session file will quote it: the pane's cwd,
  # its title and its argv. A path component may hold any byte but '/'
  # and NUL, so every one of these is a legal cwd.
  mkBreakFixtures = pkgs.writeText "kitty-scripts-breaks.py" ''
    import json
    import os
    import sys

    out = sys.argv[1]

    # kitty reads a session file with `for line in raw.splitlines()`
    # (kitty/session.py:249), so str.splitlines() IS kitty's line-break
    # definition. Ask CPython which characters those are rather than
    # believing a list in a comment -- a transcribed list is exactly
    # what left U+0085 out of the sanitiser in the first place.
    BREAKS = [
        c for c in map(chr, range(0x110000))
        if len(("a" + c + "b").splitlines()) > 1
    ]

    cases = [("U+%04X" % ord(c), c) for c in BREAKS]
    cases.append(("ALL", "".join(BREAKS)))

    for label, ch in cases:
        sess = os.path.join(out, label, "kitty-session")
        os.makedirs(sess, exist_ok=True)
        cmd = ["/bin/sh", "-c", "echo" + ch + "hi"]
        snap = [{"tabs": [{"layout": "splits", "windows": [{
            "id": 1,
            "cwd": "/tmp/we" + ch + "ird",
            "title": "pane" + ch + "title",
            "cmdline": cmd,
            "foreground_processes": [{"cmdline": cmd}],
        }]}]}]
        with open(os.path.join(sess, "snapshot.json"), "w") as fh:
            json.dump(snap, fh)
        sys.stdout.write(label + "\n")
  '';

  # `kitty @ ls` payloads for the grid-dispatch phase. Each is one tab
  # whose window list mixes real panes with the kitty-internal overlay
  # windows kitty spawns on its own behalf (boss.py builds them as
  # `[kitten_exe(), '__show_error__', ...]` and
  # `run_kitten_with_metadata('ask', ...)`).
  mkGridFixtures = pkgs.writeText "kitty-scripts-grid.py" ''
    import json
    import os
    import sys

    out = sys.argv[1]


    def win(wid, cmdline, ui=False):
        # `ui` models the env marker kitty puts on every window it
        # spawns as its OWN UI (boss.py:2359 and :2487). Measured
        # against real kitty 0.48.2 under Xvfb on 2026-09-04: the
        # hints / unicode_input / command-palette overlays each came
        # back from `kitty @ ls` with env.KITTEN_RUNNING_AS_UI == "1",
        # the user's shell pane with none.
        env = {"PWD": "/tmp"}
        if ui:
            env["KITTEN_RUNNING_AS_UI"] = "1"
        return {
            "id": wid,
            "is_focused": wid == 1,
            "cwd": "/tmp",
            "title": "w%d" % wid,
            "cmdline": cmdline,
            "env": env,
            "foreground_processes": [{"cmdline": cmdline}],
        }


    def tab(windows):
        return [{"tabs": [{
            "is_focused": True,
            "layout": "splits",
            "windows": windows,
        }]}]


    KITTEN = "/nix/store/fake-kitty/bin/kitten"
    SHELL = ["/run/current-system/sw/bin/zsh"]
    CLAUDE_SID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
    CODEX_SID = "cccc3333-cccc-4333-8333-cccccccccccc"

    codex_with_id = win(1, [
        "/usr/bin/codex", "--yolo", "touch /tmp/replayed",
    ])
    codex_with_id["cmdline"] = SHELL
    codex_with_id["codex_session_id"] = CODEX_SID
    codex_without_id = win(1, [
        "/usr/bin/codex", "touch /tmp/replayed-without-id",
    ])
    codex_without_id["cmdline"] = SHELL
    codex_indirect_without_id = win(1, [
        "/usr/bin/codex", "touch /tmp/replayed-indirectly",
    ])
    codex_indirect_without_id["cmdline"] = [
        "/bin/sh", "-c",
        "exec /usr/bin/codex 'touch /tmp/replayed-indirectly'",
    ]

    # The real 2026-09-13 failure shape: a headless Haiku scorer inherited
    # the root Codex pane's PTY and appeared first in Kitty's PID-ordered
    # process list. Stable window argv and exact typed identity are the two
    # independent owner signals exercised below.
    mixed_root = win(41, ["/usr/bin/codex", "resume", CODEX_SID])
    mixed_root["codex_session_id"] = CODEX_SID
    mixed_root["foreground_processes"] = [
        {"pid": 4101, "cmdline": [
            "/usr/bin/claude", "--model", "haiku", "--max-turns", "20",
            "--print", "score proposals",
        ]},
        {"pid": 4102, "cmdline": [
            "/usr/bin/codex", "resume", CODEX_SID,
        ]},
    ]
    mixed_shell = win(42, SHELL)
    mixed_shell["codex_session_id"] = CODEX_SID
    mixed_shell["foreground_processes"] = mixed_root["foreground_processes"]

    # No stable or exact owner signal: two interactive roots are ambiguous,
    # so selecting either by PID order is unsafe.
    mixed_ambiguous = win(43, ["/bin/sh"])
    mixed_ambiguous["foreground_processes"] = [
        {"pid": 4301, "cmdline": [
            "/usr/bin/claude", "--resume", CLAUDE_SID,
        ]},
        {"pid": 4302, "cmdline": [
            "/usr/bin/codex", "resume", CODEX_SID,
        ]},
    ]

    headless_modes = {
        "claude-print-short": ["/usr/bin/claude", "-p", "score"],
        "claude-print-long": ["/usr/bin/claude", "--print", "score"],
        "claude-bg-short": ["/usr/bin/claude", "--bg", "score"],
        "claude-bg-long": ["/usr/bin/claude", "--background", "score"],
    }

    cases = {
        # 1 real pane + kitty's config-error overlay. The overlay is
        # what kitty opened when it choked on the 75-line stub.
        "error-overlay": tab([
            win(1, SHELL),
            win(5, [KITTEN, "__show_error__", "--title", "Errors"]),
        ]),
        # 1 real pane + the close-confirmation dialog.
        "ask-dialog": tab([
            win(1, SHELL),
            win(7, [KITTEN, "ask", "--type=yesno", "--message", "close?"],
                ui=True),
        ]),
        # The overlays kitty opens from its own default bindings:
        # `hints` (boss.py:2649), `unicode_input` (:2424) and
        # `command-palette` (:2432) all reach
        # run_kitten_with_metadata (:2358) and come back as
        # `kitten <name>`. None is dunder-named and none is `ask`, so
        # a rule built on either misses all three, and a snapshot
        # taken while one is open counts it as a pane.
        "hints-overlay": tab([
            win(1, SHELL),
            win(8, [KITTEN, "hints"], ui=True),
        ]),
        "unicode-input-overlay": tab([
            win(1, SHELL),
            win(9, [KITTEN, "unicode_input"], ui=True),
        ]),
        "command-palette-overlay": tab([
            win(1, SHELL),
            win(10, [KITTEN, "command-palette"], ui=True),
        ]),
        # `resize_window` (boss.py:1803) is NOT one of kitty's wrapped
        # kittens, so it takes the OTHER branch of the same `if`
        # (:2364): `kitty +runpy 'from kittens.runner import main;
        # main()' <config-dir> <kitten> ...`, and kitty sets no env
        # marker on it at all. Measured shape, verbatim.
        "resize-window-overlay": tab([
            win(1, SHELL),
            win(11, [
                "/nix/store/fake-kitty/bin/kitty", "+runpy",
                "from kittens.runner import main; main()",
                "/home/jonathan/.config/kitty", "resize_window",
                "--horizontal-increment=2", "--vertical-increment=2",
            ]),
        ]),
        # Control: two genuine panes, no internals.
        "two-real": tab([win(1, SHELL), win(2, SHELL)]),
        # Control: a PUBLIC kitten the user ran themselves is a real
        # pane and must still be counted. Over-filtering is its own bug.
        "user-kitten": tab([
            win(1, SHELL),
            win(2, [KITTEN, "diff", "a", "b"]),
        ]),
        # A live claude pane whose argv HOLDS a restore notice. Panes
        # 1..N are launched that way by kitty-pane-add, so kitty reports
        # a multi-line cmdline for them and last.session inherits it.
        "multiline-cmd": tab([
            win(1, [
                "/opt/bin/claude", "--resume", "abc",
                "first line\nsecond line\nthird line",
            ]),
        ]),
        # last.session is executable input to kitty. A live Codex argv can
        # contain both unsafe flags and a positional prompt, neither of which
        # may be replayed when this fallback is used.
        "codex-with-id": tab([codex_with_id]),
        "codex-without-id": tab([codex_without_id]),
        "codex-indirect-without-id": tab([codex_indirect_without_id]),
        "mixed-root": tab([mixed_root]),
        "mixed-shell": tab([mixed_shell]),
        "mixed-ambiguous": tab([mixed_ambiguous]),
    }
    for index, (label, argv) in enumerate(headless_modes.items(), start=44):
        headless = win(index, argv)
        headless["foreground_processes"] = [
            {"pid": 4400 + index, "cmdline": argv},
        ]
        cases[label] = tab([headless])
    for name, data in cases.items():
        with open(os.path.join(out, name + ".json"), "w") as fh:
            json.dump(data, fh)
  '';

  # Snapshot generator for the retention phase: N real panes, plus an
  # optional kitty-internal overlay so the phase can prove the pane
  # count that drives retention is the REAL one.
  #
  # Usage: mkSnapshot <n> <path> [internal|-] [marker]
  #
  # `marker` is stamped into every pane's cwd so two snapshots can share
  # a pane COUNT while differing in CONTENT. Retention keyed on the
  # count alone cannot tell those apart, which is how a days-old
  # same-size history entry ends up shadowing the live one (phase D10).
  mkSnapshot = pkgs.writeText "kitty-scripts-snapshot.py" ''
    import json
    import sys

    n = int(sys.argv[1])
    path = sys.argv[2]
    internal = len(sys.argv) > 3 and sys.argv[3] == "internal"
    marker = sys.argv[4] if len(sys.argv) > 4 else "generic"

    wins = []
    for i in range(n):
        wins.append({
            "id": i + 1,
            "cwd": "/tmp/" + marker,
            "title": "pane%d" % (i + 1),
            "cmdline": ["/bin/sh"],
            "foreground_processes": [{"cmdline": ["/bin/sh"]}],
        })
    if internal:
        overlay = ["/nix/store/fake/bin/kitten", "__show_error__", "-t", "E"]
        wins.append({
            "id": 900,
            "cwd": "/tmp",
            "title": "error overlay",
            "cmdline": overlay,
            "foreground_processes": [{"cmdline": overlay}],
        })
    with open(path, "w") as fh:
        json.dump([{"tabs": [{"layout": "splits", "windows": wins}]}], fh)
  '';

  # `kitty @ ls` payloads for the reflow phase. Unlike the grid
  # fixtures above these carry the FULL topology kitty really reports —
  # per-tab `layout_state.pairs` (kitty/tabs.py:1461 ->
  # layout/splits.py:959) and `groups` (tabs.py:1465) — because that
  # tree is the only thing kitty-panes-reflow can compare against to
  # decide it has nothing to do.
  #
  # Every serialized tree here is written out by hand from the shapes
  # observed against real kitty 0.48.2 (tasks/findings.md), NOT
  # generated by the same helper the script uses. A fixture that
  # recomputed the expected shape with the implementation's own
  # function would agree with any bug it contained.
  #
  # Note `horizontal` appears only on the vertically-split (stacked)
  # pairs: Pair.serialize (layout/splits.py:42-45) emits the key only
  # when it is False.
  mkReflowFixtures = pkgs.writeText "kitty-scripts-reflow.py" ''
    import json
    import os
    import sys

    out = sys.argv[1]

    SHELL = ["/run/current-system/sw/bin/zsh"]
    KITTEN = "/nix/store/fake-kitty/bin/kitten"


    def win(wid, cmdline=None, focused=False):
        cl = cmdline or SHELL
        return {
            "id": wid,
            "is_focused": focused,
            "is_active": focused,
            "cwd": "/tmp",
            "title": "w%d" % wid,
            "cmdline": cl,
            "foreground_processes": [{"cmdline": cl}],
        }


    def tab(tid, pairs, groups, windows, layout="splits", focused=True):
        """One tab. `pairs=None` means a non-splits layout (stack)."""
        state = {"class": "Splits" if layout == "splits" else "Stack"}
        if pairs is not None:
            state["pairs"] = pairs
        return {
            "id": tid,
            "is_focused": focused,
            "is_active": focused,
            "layout": layout,
            "layout_state": state,
            "groups": groups,
            "windows": windows,
        }


    def osw(oid, tabs, focused=True):
        return {
            "id": oid,
            "is_focused": focused,
            "is_active": focused,
            "tabs": tabs,
        }


    def grp(gid, wids):
        return {"id": gid, "windows": wids}


    def stacked(gids):
        """One column: nested vertical pairs, top-most first."""
        if len(gids) == 1:
            return {"one": gids[0]}
        node = gids[-1]
        for g in reversed(gids[:-1]):
            node = {"horizontal": False, "one": g, "two": node}
        return node


    def canon(gids):
        """The canonical grid tree, transcribed from findings.md."""
        n = len(gids)
        if n == 1:
            return {"one": gids[0]}
        if n == 2:
            return {"one": gids[0], "two": gids[1]}
        left = {"horizontal": False, "one": gids[0], "two": gids[2]}
        if n == 3:
            return {"one": left, "two": gids[1]}
        return {
            "one": left,
            "two": {"horizontal": False, "one": gids[1], "two": gids[3]},
        }


    def column(n, first_win=1, first_grp=101, tid=1, layout="splits",
               focused=True):
        """A tab of `n` panes stacked in one column."""
        wids = list(range(first_win, first_win + n))
        gids = list(range(first_grp, first_grp + n))
        return tab(
            tid,
            stacked(gids) if layout == "splits" else None,
            [grp(g, [w]) for g, w in zip(gids, wids)],
            [win(w, focused=(focused and w == first_win)) for w in wids],
            layout=layout,
            focused=focused,
        )


    def grid(n, first_win=1, first_grp=101, tid=1, focused=True):
        """A tab of `n` panes already in the canonical grid.

        Group order mirrors what kitty reports after the rebuild
        (findings.md observed groups [(27,[1]),(29,[3]),(28,[2]),
        (30,[4])]): UL, LL, UR, LR.
        """
        wids = list(range(first_win, first_win + n))
        gids = list(range(first_grp, first_grp + n))
        slot_order = [i for i in (0, 2, 1, 3) if i < n]
        return tab(
            tid,
            canon(gids),
            [grp(gids[i], [wids[i]]) for i in slot_order],
            [win(w, focused=(focused and w == first_win)) for w in wids],
            focused=focused,
        )


    OVERLAY = [KITTEN, "__show_error__", "--title", "Errors"]

    cases = {}

    # Already canonical, in every remainder shape. Reflow must be a
    # pure no-op on each: exit 0, no detach, no focus change.
    cases["canonical-4"] = [osw(1, [grid(4)])]
    cases["canonical-1"] = [osw(1, [grid(1)])]
    cases["canonical-2"] = [osw(1, [grid(2)])]
    cases["canonical-3"] = [osw(1, [grid(3)])]
    # 4 + remainder across two tabs — the n>4 canonical forms.
    for rest in (1, 2, 3):
        cases["canonical-4-plus-%d" % rest] = [osw(1, [
            grid(4),
            grid(rest, first_win=5, first_grp=201, tid=2, focused=False),
        ])]

    # Canonical, but the user has dragged a divider off centre. kitty
    # serializes that as a `bias` key (splits.py:46-47). Rebuilding
    # the tab would silently re-equalize it, so this must stay a
    # no-op.
    biased = canon([101, 102, 103, 104])
    biased["bias"] = 0.3
    biased["one"]["bias"] = 0.7
    cases["canonical-4-biased"] = [osw(1, [tab(
        1, biased,
        [grp(101, [1]), grp(103, [3]), grp(102, [2]), grp(104, [4])],
        [win(1, focused=True), win(2), win(3), win(4)],
    )])]

    # Canonical grid + kitty's own error overlay. boss.py:2485-2494
    # builds it with overlay_for=<window id>, so it joins that
    # window's GROUP rather than taking a grid slot of its own.
    cases["canonical-4-overlay"] = [osw(1, [tab(
        1, canon([101, 102, 103, 104]),
        [grp(101, [1, 90]), grp(103, [3]), grp(102, [2]), grp(104, [4])],
        [win(1, focused=True), win(2), win(3), win(4),
         win(90, cmdline=OVERLAY)],
    )])]

    # The same overlay on a NON-canonical tab: the plan must move
    # three panes and must never name the overlay's window id.
    cases["stacked-3-overlay"] = [osw(1, [tab(
        1, stacked([101, 102, 103]),
        [grp(101, [1, 90]), grp(102, [2]), grp(103, [3])],
        [win(1, focused=True), win(2), win(3), win(90, cmdline=OVERLAY)],
    )])]

    # N panes stacked in one column — the shape a bad restore leaves
    # behind. 5/6/7 cover the n%4 in {1,2,3} spill-to-a-second-tab
    # forms.
    for n in (5, 6, 7):
        cases["stacked-%d" % n] = [osw(1, [column(n)])]

    # A tab in `stack` layout: no `pairs` at all, so it can never be
    # canonical and reflow has to `goto-layout splits`.
    cases["stack-layout"] = [osw(1, [column(4, layout="stack")])]

    # 2 + 2 across two tabs is four panes in the wrong PLACE: the
    # canonical form for 4 is one tab.
    cases["split-tabs-2-2"] = [osw(1, [
        grid(2),
        grid(2, first_win=3, first_grp=201, tid=2, focused=False),
    ])]

    # The same six stacked panes, but the user has alt-tabbed to a
    # SECOND kitty OS window since the plan was built. Serving this
    # from the middle of a reflow models exactly that race:
    # `detach-window --target-tab new` creates its tab in whatever OS
    # window is current WHEN IT RUNS (boss.py:3325 ->
    # current_os_window()), so carrying on here scatters the panes
    # into a window the plan never looked at.
    cases["race-after"] = [
        osw(1, [column(6)], focused=False),
        osw(2, [column(2, first_win=201, first_grp=401)], focused=True),
    ]

    # `kitty @ ls` returns a LIST of OS windows. Reflow must scope to
    # exactly one — here the focused one, whose panes are 201..203.
    cases["two-os-windows"] = [
        osw(1, [column(6, first_win=11, first_grp=301, focused=False)],
            focused=False),
        osw(2, [column(3, first_win=201, first_grp=401)], focused=True),
    ]

    for name, data in cases.items():
        with open(os.path.join(out, name + ".json"), "w") as fh:
            json.dump(data, fh)
  '';

in
pkgs.runCommand "kitty-scripts-harness"
  {
    nativeBuildInputs = [
      underTest
      pkgs.python3
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.git
      pkgs.jq
      # flock, for the concurrent-reflow assertion (E11).
      pkgs.util-linux
    ];
  } (import ../lib/script.nix ./kitty-scripts-harness.sh {
    mkFixtures = mkFixtures;
    mkBreakFixtures = mkBreakFixtures;
    mkLineCheck = mkLineCheck;
    mkStubExec = mkStubExec;
    mkGridFixtures = mkGridFixtures;
    mkSnapshot = mkSnapshot;
    mkReflowFixtures = mkReflowFixtures;
    mkStubArgv = mkStubArgv;
    deployedZshrc = deployedZshrc;
    deployedZshenv = deployedZshenv;
    python3 = pkgs.python3;
    underTest = underTest;
  })
