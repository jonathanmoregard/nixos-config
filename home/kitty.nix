{ pkgs, lib, ... }:
let
  # Shared Python: is this `kitty @ ls` window one of kitty's own rather than a
  # user pane? Requires `import os` in the consuming script.
  kittyInternalWindowPy = ''
    # kitty sets KITTEN_RUNNING_AS_UI=1 in every window it spawns as its own UI
    # (kittens such as ask and hints, the __show_error__ overlay), and kitty @ ls
    # reports it, since ls omits only env vars common to every window. The
    # marker, not a kitten name list, is the rule: a kitten diff the user typed
    # has no marker and stays a real pane.
    UI_KITTEN_ENV = "KITTEN_RUNNING_AS_UI"

    # This module's own overlay (kitty-panes-reflow's refusal notice) is not a
    # pane either. It has its own variable: KITTEN_RUNNING_AS_UI is kitty's.
    OWN_UI_ENV = "KITTY_SESSION_UI"


    def _kitten_subcommand(cmdline):
        """The kitten sub-command name, or None when not a kitten call.

        Both spellings: kitty >= 0.42 execs `kitten <name>`, older
        builds (and anything restored from an old snapshot) used
        `kitty +kitten <name>`.
        """
        if not cmdline:
            return None
        exe = os.path.basename(cmdline[0])
        if exe == "kitten" and len(cmdline) > 1:
            return cmdline[1]
        if exe == "kitty" and len(cmdline) > 2 and cmdline[1] == "+kitten":
            return cmdline[2]
        return None


    def _is_kitten_runner(cmdline):
        """True for kitty's Python kitten-runner spawn shape.

        A kitten kitty ships no wrapped binary for takes the other
        branch of the same `if` (boss.py:2364) and gets NO env marker:
        `kitty +runpy 'from kittens.runner import main; main()'
        <config-dir> <kitten> ...`. `resize_window` is the one
        reachable from a default binding; measured verbatim in the
        same Xvfb run. Structural rather than a name — nobody types
        +runpy.
        """
        return (
            len(cmdline) > 2
            and os.path.basename(cmdline[0]) == "kitty"
            and cmdline[1] == "+runpy"
            and "kittens.runner" in cmdline[2]
        )


    def is_internal_window(cmdline):
        """True for a cmdline kitty spawned as its own chrome.

        The cmdline-only fallback, for the places no environment is
        available: kitty's `foreground_processes` entries carry a
        cmdline and nothing else. Dunder names are kitty-private by
        convention — not in `kitten --help`, and a user cannot mean to
        run one.
        """
        if _is_kitten_runner(cmdline):
            return True
        sub = _kitten_subcommand(cmdline)
        if sub is None:
            return False
        return len(sub) > 4 and sub.startswith("__") and sub.endswith("__")


    def window_is_internal(win):
        """True for a `kitty @ ls` window that is kitty's own chrome.

        Env markers first — kitty's own record of having spawned the
        window itself, which is the only signal that separates a
        `hints` overlay from a `kitten diff` the user ran, and ours for
        the windows this module opens to talk to the user. Then the
        cmdline shapes, which survive the death of the process the
        same way pane_cmd's preference for `cmdline` does.
        """
        env = win.get("env") or {}
        if env.get(UI_KITTEN_ENV) == "1" or env.get(OWN_UI_ENV) == "1":
            return True
        if is_internal_window(win.get("cmdline") or []):
            return True
        fg = win.get("foreground_processes") or []
        return any(
            is_internal_window(fp.get("cmdline") or []) for fp in fg
        )
  '';

  # Shared Python: quote one value for a kitty session file. Requires
  # `import re` and `import shlex` in the consuming script.
  kittySessionTokenPy = ''
    # A session file is parsed line by line and shlex.quote keeps newlines, so a
    # multi-line value would split one launch into several directives: line
    # breaks are replaced before quoting. The class is exactly what
    # str.splitlines() splits on; tests/kitty-scripts.nix re-derives it from
    # CPython on every build.
    LINEBREAKS = re.compile(
        "[\\r\\n\\v\\f\\x1c-\\x1e\\x85\\u2028\\u2029]"
    )


    def session_token(value):
        """One quoted token that cannot break a session-file line."""
        return shlex.quote(LINEBREAKS.sub(" ", value))
  '';

  # Shared Python: see through the pane-0 launcher. Pane 0's restore notice is
  # multi-line and cannot travel in the line-oriented --session stub, so the
  # stub launches this script in --exec-pane0 mode, which restores the notice
  # from JSON and execs the real command. kitty records that launcher as pane
  # 0's cmdline, so every reader of `window.cmdline` must unwrap it, or the
  # next restore execs the launcher itself in a loop. Requires `import json` in
  # consumers.
  kittyPane0LaunchPy = ''
    PANE0_FLAG = "--exec-pane0"
    BOOTSTRAP_FLAG = "--bootstrap"

    # Set to the exec'ing pid just before --exec-pane0 hands the pane over.
    # execvp keeps the pid, so finding our own pid here means an exec loop,
    # which is refused. A pid rather than "1" keeps a kitty started from a
    # restored pane out of the guard.
    PANE0_EXEC_ENV = "KITTY_PANE0_EXEC"


    def is_pane0_launcher(cmdline):
        """True when running `cmdline` would re-enter --exec-pane0.

        Recognised by the flag in argv position 1, not by the script's
        name: the name is a store path in production and whatever a
        test copied it to elsewhere. Over-matching is the safe
        direction — a real command that happened to be
        `<anything> --exec-pane0 ...` loses nothing but a launcher this
        module put there.
        """
        cmdline = cmdline or []
        return len(cmdline) >= 2 and cmdline[1] == PANE0_FLAG


    def unwrap_pane0(cmdline):
        """The real argv inside the pane-0 launcher, else cmdline.

        Empty for a launcher recorded in the pre-2026-09-04 shape
        (`[kitty-restore-session, --exec-pane0]`, nothing after it),
        which is how a snapshot already carrying the self-referential
        record is defused: pane_cmd() falls through it to the pane's
        live foreground process instead of restoring the launcher.
        """
        cmdline = cmdline or []
        if is_pane0_launcher(cmdline):
            if len(cmdline) >= 4 and cmdline[2] == BOOTSTRAP_FLAG:
                try:
                    resume = json.loads(cmdline[3])
                except (TypeError, ValueError):
                    return []
                if (
                    isinstance(resume, list)
                    and resume
                    and all(isinstance(arg, str) for arg in resume)
                ):
                    return resume
                return []
            return cmdline[2:]
        return cmdline
  '';

  # One source of truth for both Codex classifiers below. The Python
  # snapshot/enrich/restore path and Bash SessionStart ancestry path must
  # skip exactly the same value-taking globals before looking for the real
  # subcommand; drift here turns one-shot children into resumable panes.
  codexNoninteractiveSubcommands = [
    "exec" "e" "mcp" "mcp-server" "app-server" "completion"
    "sandbox" "debug" "apply" "a" "cloud" "login" "logout"
    "features" "responses-api-proxy" "review" "plugin"
    "remote-control" "update" "doctor" "archive" "delete"
    "unarchive" "exec-server" "help"
  ];
  codexOptionsWithValue = [
    "-c" "--config" "-m" "--model" "-p" "--profile"
    "-s" "--sandbox" "-a" "--ask-for-approval" "-C" "--cd"
    "--add-dir" "--enable" "--disable" "--remote"
    "--remote-auth-token-env" "--local-provider"
  ];
  codexVariadicOptions = [ "-i" "--image" ];
  codexVariadicInlinePatterns = map
    (option:
      if lib.hasPrefix "--" option then "${option}=*" else "${option}?*")
    codexVariadicOptions;
  codexNoninteractiveFlags = [ "-h" "--help" "-V" "--version" ];
  pythonStringSet = values:
    "{\n"
    + lib.concatMapStringsSep "\n"
      (value: "        ${builtins.toJSON value},") values
    + "\n    }";

  # Shared Python: keep a restored Claude Code pane inside claude-egress.slice,
  # a security control (modules/nixos/claude-egress-observe.nix) that restored
  # panes, as children of kitty's scope, would escape. The policy lives in the
  # `_claude_slice` zsh function (home/claude-egress-slice.nix), reached by
  # sourcing the rc in a non-interactive zsh: under `zsh -i -c`, an rc that
  # execs for interactive shells (tmux auto-attach) never runs the command. The
  # claude path is passed as `$0`, so a missing function still starts claude.
  # Requires `import os`, and kittyPane0LaunchPy interpolated before it.
  claudeSliceLaunchPy = ''
    # By store path, not $SHELL, which may be unset in the background restore
    # process. `-c` exits after the launcher, so the pane lives as long as
    # claude.
    SLICE_SHELL = "${pkgs.zsh}/bin/zsh"
    SLICE_MARK = "_claude_slice"
    SLICE_SCRIPT = (
        'source ''${ZDOTDIR:-$HOME}/.zshrc; '
        'if typeset -f _claude_slice >/dev/null; then '
        '_claude_slice "$@"; '
        'else '
        "print -ru2 -- 'claude-egress: UNOBSERVED "
        "(_claude_slice is not defined in this shell, so this restored "
        "pane runs Claude Code outside claude-egress.slice)'; "
        'exec "$0" "$@"; '
        'fi'
    )


    def _is_claude_exe(cmdline):
        """True when cmdline[0] is the claude-code CLI itself."""
        if not cmdline:
            return False
        return os.path.basename(cmdline[0]) == "claude"


    CLAUDE_NONINTERACTIVE_FLAGS = {
        "-p", "--print", "--bg", "--background",
    }


    def _is_claude_exe_interactive(cmdline):
        """True only for a Claude conversation that owns a terminal."""
        return _is_claude_exe(cmdline) and not any(
            arg in CLAUDE_NONINTERACTIVE_FLAGS for arg in cmdline[1:]
        )


    # Only Codex's interactive TUI can be resumed. A positional prompt is also
    # an interactive root call, hence a deny-list of non-TUI subcommands.
    CODEX_NONINTERACTIVE = ${pythonStringSet codexNoninteractiveSubcommands}
    CODEX_OPTIONS_WITH_VALUE = ${pythonStringSet codexOptionsWithValue}
    CODEX_VARIADIC_OPTIONS = ${pythonStringSet codexVariadicOptions}
    CODEX_NONINTERACTIVE_FLAGS = ${pythonStringSet codexNoninteractiveFlags}


    def _is_codex_exe(cmdline):
        """True when cmdline[0] is the Codex CLI itself."""
        return bool(cmdline) and os.path.basename(cmdline[0]) == "codex"


    def _codex_subcommand(cmdline):
        """First Codex subcommand or global exit flag before `--`.

        Codex 0.146.0 declares image as `<FILE>...`: a separated `-i` or
        `--image` absorbs every following non-option token. An attached
        value (`-ifile` or `--image=file`) completes that occurrence, so
        the next token is parsed normally. `--` ends option parsing and
        makes even help/version spellings part of the interactive prompt.
        """
        args = (cmdline or [])[1:]
        index = 0
        while index < len(args):
            arg = args[index]
            if arg == "--":
                return None
            if arg in CODEX_NONINTERACTIVE_FLAGS:
                return arg
            if arg in CODEX_OPTIONS_WITH_VALUE:
                index += 2
                continue
            if arg in CODEX_VARIADIC_OPTIONS:
                index += 1
                while index < len(args) and not args[index].startswith("-"):
                    index += 1
                continue
            if any(
                arg.startswith(option + "=")
                if option.startswith("--")
                else arg.startswith(option) and len(arg) > len(option)
                for option in CODEX_VARIADIC_OPTIONS
            ):
                index += 1
                continue
            if arg.startswith("-"):
                index += 1
                continue
            return arg
        return None


    def _is_codex_exe_interactive(cmdline):
        """True for Codex TUI root/resume/fork, never exec/services."""
        if not _is_codex_exe(cmdline):
            return False
        command = _codex_subcommand(cmdline)
        return command not in (
            CODEX_NONINTERACTIVE | CODEX_NONINTERACTIVE_FLAGS
        )


    def unwrap_slice(cmdline):
        """The claude argv inside a slice launcher, else cmdline.

        Every "is this a claude pane" question has to see through the
        launcher. kitty records `window.cmdline` as what it spawned,
        which after a restore is the zsh launcher rather than claude —
        and that field is precisely what identifies a ZOMBIE pane
        (claude gone, an orphaned stdio MCP server still holding the
        pty). Without this, one restore would strip a pane of its
        claude identity and the next would relaunch the orphan.
        """
        cmdline = cmdline or []
        if (
            len(cmdline) > 3
            and os.path.basename(cmdline[0]) == "zsh"
            and cmdline[1] == "-c"
            and SLICE_MARK in cmdline[2]
        ):
            return cmdline[3:]
        return cmdline


    def unwrap_launchers(cmdline):
        """The pane's own argv under every launcher this module adds.

        Pane 0 is reached through BOTH of them: kitty spawns the
        --exec-pane0 launcher, whose argv is the slice launcher, whose
        argv is claude. Anything that asks "is this a claude pane" of a
        `window.cmdline` has to strip both, in that order, or a
        restored pane 0 loses its identity on the next snapshot.
        """
        return unwrap_slice(unwrap_pane0(cmdline))


    def _is_claude(cmdline):
        """True when this pane's command is claude, wrapped or not."""
        return _is_claude_exe(unwrap_launchers(cmdline))


    def _is_codex(cmdline):
        """True when this pane's command is an interactive Codex TUI."""
        return _is_codex_exe_interactive(unwrap_launchers(cmdline))


    def _agent_kind(cmdline):
        """The interactive agent kind under this module's launchers."""
        inner = unwrap_launchers(cmdline)
        if _is_claude_exe_interactive(inner):
            return "claude"
        if _is_codex_exe_interactive(inner):
            return "codex"
        return None


    def _is_agent_executable(cmdline):
        """True for any Claude or Codex argv, interactive or headless."""
        inner = unwrap_launchers(cmdline)
        return _is_claude_exe(inner) or _is_codex_exe(inner)


    def _snapshot_agent_kind(win):
        """Exact recorded kind, only when one valid identity exists."""
        kinds = []
        for kind in ("claude", "codex"):
            sid = win.get(kind + "_session_id")
            if isinstance(sid, str) and UUID_RE.fullmatch(sid):
                kinds.append(kind)
        return kinds[0] if len(kinds) == 1 else None


    def select_pane_agent(win, expected_kind=None):
        """Return (kind, argv) for pane owner, or (None, None).

        Kitty's stable window argv is strongest: it records what Kitty
        launched, not every process that later inherited the PTY. A typed
        identity can otherwise select its matching live root. With neither,
        mixed live agent kinds are ambiguous and must not be guessed by PID
        order.
        """
        stable = unwrap_pane0(win.get("cmdline") or [])
        stable_kind = _agent_kind(stable)
        if stable_kind:
            return stable_kind, stable

        candidates = []
        for process in win.get("foreground_processes") or []:
            argv = process.get("cmdline") or []
            kind = _agent_kind(argv)
            if kind:
                candidates.append((kind, argv))

        if expected_kind in {"claude", "codex"}:
            for kind, argv in candidates:
                if kind == expected_kind:
                    return kind, argv
            return None, None

        if candidates and len({kind for kind, _argv in candidates}) == 1:
            return candidates[0]
        return None, None


    def slice_launch(cmdline):
        """How a claude pane must actually be spawned.

        Unwraps first, so wrapping is idempotent: a snapshot taken
        after a restore already holds a wrapped cmdline and must not
        grow a second launcher on the next one. Non-claude panes are
        returned untouched — the slice is for Claude Code, and putting
        a shell in it would make the egress report meaningless.
        """
        inner = unwrap_launchers(cmdline)
        if not _is_claude_exe(inner):
            # Returned as recorded, minus the pane-0 launcher: handing that
            # back as the command is the exec loop.
            return unwrap_pane0(cmdline)
        return [SLICE_SHELL, "-c", SLICE_SCRIPT] + inner
  '';

  # `kitty @ ls` JSON to a kitty session file
  # (https://sw.kovidgoyal.net/kitty/overview/#startup-sessions): topology,
  # layouts, cwds, titles. Not foreground commands or scrollback; kitty has no
  # API for those.
  kittySessionConvert = pkgs.writers.writePython3Bin "kitty-session-convert" {} ''
    import json
    import os
    import re
    import shlex
    import sys


    ${kittySessionTokenPy}

    ${kittyInternalWindowPy}

    ${kittyPane0LaunchPy}

    ${claudeSliceLaunchPy}

    UUID_RE = re.compile(
        r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-"
        r"[0-9a-f]{4}-[0-9a-f]{12}$"
    )


    def clean_user_shell():
        """Open a shell without replaying any recorded command wrapper."""
        return [os.environ.get("SHELL") or "/bin/sh"]


    def pane_cmd(win):
        """The command this pane should be recorded as running.

        Mirrors kitty-restore-session's owner selector. Stable Kitty argv
        wins; exact recorded kind filters live roots; mixed agent kinds with
        neither signal fail safe. Keeps last.session an honest rendering of
        restore and keeps pane-0 launchers out of executable session input.
        """
        fg = win.get("foreground_processes") or []
        kind, cl = select_pane_agent(win, _snapshot_agent_kind(win))
        if cl:
            if kind == "claude":
                sid = win.get("claude_session_id")
                if isinstance(sid, str) and UUID_RE.fullmatch(sid):
                    return [unwrap_launchers(cl)[0], "--resume", sid]
                return cl
            if kind == "codex":
                sid = win.get("codex_session_id")
                if isinstance(sid, str) and UUID_RE.fullmatch(sid):
                    return [unwrap_launchers(cl)[0], "resume", sid]
                return clean_user_shell()
        wc = unwrap_pane0(win.get("cmdline") or [])
        if wc and not _is_agent_executable(wc):
            return wc
        first = (fg[0].get("cmdline") or []) if fg else []
        if first and not _is_agent_executable(first):
            return first
        return clean_user_shell()


    data = json.load(sys.stdin)
    out = []
    for i, osw in enumerate(data):
        if i > 0:
            out.append("new_os_window")
        for j, tab in enumerate(osw.get("tabs", [])):
            if j > 0:
                title = tab.get("title", "")
                out.append(f"new_tab {title}".rstrip())
            layout = tab.get("layout", "")
            if layout:
                out.append(f"layout {layout}")
            # Each `launch` opens a window in the current tab. cwd goes inline
            # as --cwd: a `cd` directive between launches can make kitty open
            # extra OS windows.
            for win in tab.get("windows", []):
                # Skip kitty's own chrome: restoring it re-shows a dialog and
                # inflates the pane count every other script relies on.
                if window_is_internal(win):
                    continue
                cwd = win.get("cwd")
                wtitle = win.get("title", "")
                # Restore puts claude panes in claude-egress.slice, so
                # last.session does too; a bare claude here would start an
                # unobserved session.
                cmdline = slice_launch(pane_cmd(win))
                parts = ["launch"]
                if cwd:
                    parts.append("--cwd")
                    parts.append(session_token(cwd))
                if wtitle:
                    parts.append("--title")
                    parts.append(session_token(wtitle))
                if cmdline:
                    parts.extend(session_token(a) for a in cmdline)
                out.append(" ".join(parts))
    sys.stdout.write("\n".join(out) + "\n")
  '';

  # Add a new pane following a deterministic 2x2-per-tab grid pattern:
  #   pane 1: full
  #   pane 2: vsplit (right half)
  #   pane 3: hsplit on left side  → upper-left / lower-left
  #   pane 4: hsplit on right side → upper-right / lower-right
  #   pane 5+: new tab, repeat
  kittyPaneAdd = pkgs.writers.writePython3Bin "kitty-pane-add" {} ''
    """Add a pane following the 2x2-per-tab grid.

    Usage: kitty-pane-add [--cwd DIR] [--title T] [--env NAME=VALUE]
                          [-- CMD ARGS...]
    """
    import glob
    import json
    import os
    import re
    import subprocess
    import sys


    ${kittyInternalWindowPy}

    def _answers(sock):
        """True when a live kitty is listening on `sock`."""
        r = subprocess.run(
            ["kitty", "@", "--to", sock, "ls"],
            capture_output=True, timeout=3,
        )
        return r.returncode == 0


    def find_socket():
        """Locate the kitty to talk to, preferring the one that spawned us.

        kitty exports KITTY_LISTEN_ON into every window it launches, so
        the ctrl+n binding (`launch --type=background kitty-pane-add`)
        already knows the right socket. The glob is the fallback for
        invocations from outside kitty, and it only ever knew about the
        `unix:/tmp/kitty.sock` default -- it finds nothing if listen_on
        is ever moved. Both candidates are still probed, so a stale
        KITTY_LISTEN_ON falls through to the glob instead of failing.
        """
        env_sock = os.environ.get("KITTY_LISTEN_ON")
        if env_sock and _answers(env_sock):
            return env_sock
        for f in sorted(glob.glob("/tmp/kitty.sock-*")):
            if _answers(f"unix:{f}"):
                return f"unix:{f}"
        return None


    def parse_args(argv):
        cwd = None
        title = None
        env = []
        cmd = []
        i = 1
        while i < len(argv):
            a = argv[i]
            if a == "--cwd":
                cwd = argv[i + 1]
                i += 2
            elif a == "--title":
                title = argv[i + 1]
                i += 2
            elif a == "--env":
                spec = argv[i + 1]
                name, sep, _value = spec.partition("=")
                if not sep or not re.fullmatch(r"[A-Z_][A-Z0-9_]*", name):
                    print(f"invalid env assignment: {spec}", file=sys.stderr)
                    sys.exit(2)
                env.append(spec)
                i += 2
            elif a == "--":
                cmd = argv[i + 1:]
                break
            else:
                print(f"unknown arg: {a}", file=sys.stderr)
                sys.exit(2)
        return cwd, title, env, cmd


    def main():
        cwd, title, env, cmd = parse_args(sys.argv)
        sock = find_socket()
        if not sock:
            print("no live kitty", file=sys.stderr)
            sys.exit(1)

        ls_out = subprocess.check_output(
            ["kitty", "@", "--to", sock, "ls"], text=True,
        )
        data = json.loads(ls_out)
        active_tab = None
        focused_win = None
        for osw in data:
            for tab in osw.get("tabs", []):
                if tab.get("is_focused"):
                    active_tab = tab
                    for w in tab.get("windows", []):
                        if w.get("is_focused"):
                            focused_win = w
                            break
                    break
            if active_tab:
                break
        if not active_tab:
            active_tab = data[0]["tabs"][0] if data else None
        if not active_tab:
            print("no tab", file=sys.stderr)
            sys.exit(1)

        # Inherit cwd from the focused window, but not from an overlay kitty
        # focused itself: its cwd is wherever kitty happened to be.
        if (
            cwd is None
            and focused_win is not None
            and not window_is_internal(focused_win)
        ):
            cwd = focused_win.get("cwd")

        # Count real panes only: an overlay kitty opened in the same tab
        # (config error, close confirmation) would shift the split sequence a
        # step and stack every added pane in one column.
        windows = [
            w for w in active_tab.get("windows", [])
            if not window_is_internal(w)
        ]
        count = len(windows)

        common = []
        if cwd:
            common += ["--cwd", cwd]
        if title:
            common += ["--title", title]
        for spec in env:
            common += ["--env", spec]

        def run(*xs):
            result = subprocess.run(
                ["kitty", "@", "--to", sock, *xs],
                check=True, capture_output=True, text=True,
            )
            if xs and xs[0] == "launch":
                # `kitty @ launch` prints the created window id. Restore
                # persists it as a cross-check for the in-pane bootstrap.
                sys.stdout.write(result.stdout)

        # Window ids auto-increment: the smallest is the full-height left
        # pane, the second the vsplit right pane.
        sorted_ids = sorted(w["id"] for w in windows)
        if count == 0:
            run("launch", *common, *cmd)
        elif count == 1:
            run("launch", "--location=vsplit", *common, *cmd)
        elif count == 2:
            run("focus-window", f"--match=id:{sorted_ids[0]}")
            run("launch", "--location=hsplit", *common, *cmd)
        elif count == 3:
            run("focus-window", f"--match=id:{sorted_ids[1]}")
            run("launch", "--location=hsplit", *common, *cmd)
        else:
            run("launch", "--type=tab", *common, *cmd)


    if __name__ == "__main__":
        main()
  '';

  # One atomic typed-registry writer for SessionStart and the no-hook restore
  # bootstrap. New rows have five fields; legacy four-field rows are kept
  # byte-for-byte until the enricher prunes them.
  kittyPaneRegistryWrite = pkgs.writers.writePython3Bin
    "kitty-pane-registry-write" {} ''
      import argparse
      import fcntl
      import os
      import re
      import stat
      import tempfile
      import time


      UUID_RE = re.compile(
          r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-"
          r"[0-9a-f]{4}-[0-9a-f]{12}$"
      )


      def fail(message):
          raise SystemExit("kitty-pane-registry-write: " + message)


      def test_trace(event):
          path = os.environ.get("KITTY_RESTORE_TEST_TRACE")
          if os.environ.get("KITTY_RESTORE_TEST") != "1" or not path:
              return
          with open(path, "a") as trace:
              trace.write(event + "\n")
              trace.flush()
              os.fsync(trace.fileno())


      parser = argparse.ArgumentParser()
      parser.add_argument("--window-id", required=True)
      parser.add_argument("--kind", required=True)
      parser.add_argument("--session-id", required=True)
      parser.add_argument("--cwd", required=True)
      args = parser.parse_args()

      if not re.fullmatch(r"[0-9]+", args.window_id):
          fail("window id must be decimal")
      if args.kind not in {"claude", "codex"}:
          fail("kind must be claude or codex")
      if not UUID_RE.fullmatch(args.session_id):
          fail("session id must be a canonical lowercase UUID")
      if (
          not os.path.isabs(args.cwd)
          or "\0" in args.cwd
          or "\t" in args.cwd
          or len(args.cwd.splitlines()) != 1
      ):
          fail("cwd must be absolute and contain no row separators")

      cache_base = os.environ.get(
          "XDG_CACHE_HOME", os.path.join(os.path.expanduser("~"), ".cache")
      )
      directory = os.path.join(cache_base, "kitty-session")
      if os.path.lexists(directory) and os.path.islink(directory):
          fail("refusing symlink registry directory")
      os.makedirs(directory, mode=0o700, exist_ok=True)
      if os.path.islink(directory) or not os.path.isdir(directory):
          fail("registry directory is not a real directory")
      os.chmod(directory, 0o700)

      registry = os.path.join(directory, "pane-sessions.tsv")
      lock_path = os.path.join(directory, ".pane-sessions.lock")
      nofollow = getattr(os, "O_NOFOLLOW", 0)
      lock_fd = os.open(
          lock_path,
          os.O_RDWR | os.O_CREAT | os.O_CLOEXEC | nofollow,
          0o600,
      )
      try:
          os.fchmod(lock_fd, 0o600)
          fcntl.flock(lock_fd, fcntl.LOCK_EX)
          old_rows = []
          if os.path.lexists(registry):
              info = os.lstat(registry)
              if not stat.S_ISREG(info.st_mode):
                  fail("refusing non-regular registry")
              old_fd = os.open(registry, os.O_RDONLY | os.O_CLOEXEC | nofollow)
              with os.fdopen(old_fd, "r", errors="replace") as old:
                  old_rows = old.readlines()

          tmp_fd, tmp_path = tempfile.mkstemp(
              dir=directory, prefix=".pane-sessions.tsv."
          )
          try:
              os.fchmod(tmp_fd, 0o600)
              with os.fdopen(tmp_fd, "w") as out:
                  tmp_fd = -1
                  for row in old_rows:
                      if row.split("\t", 1)[0] != args.window_id:
                          out.write(row)
                  out.write(
                      "\t".join((
                          args.window_id,
                          args.kind,
                          args.session_id,
                          args.cwd,
                          str(int(time.time())),
                      )) + "\n"
                  )
                  out.flush()
                  os.fsync(out.fileno())
                  test_trace("file-fsync")
              os.replace(tmp_path, registry)
              test_trace("replace")
              os.chmod(registry, 0o600)
              directory_fd = os.open(
                  directory,
                  os.O_RDONLY | os.O_CLOEXEC
                  | getattr(os, "O_DIRECTORY", 0) | nofollow,
              )
              try:
                  os.fsync(directory_fd)
              finally:
                  os.close(directory_fd)
              test_trace("directory-fsync")
          finally:
              if tmp_fd >= 0:
                  os.close(tmp_fd)
              try:
                  os.unlink(tmp_path)
              except FileNotFoundError:
                  tmp_path = ""
      finally:
          os.close(lock_fd)
    '';

  # Rearrange a running kitty's panes into the grid kitty-pane-add creates
  # without respawning them (they may be long-lived claude sessions), using
  # kitty @ detach-window. It rebuilds into fresh empty tabs because no
  # remote-control command puts a window at a chosen slot of a splits tree.
  kittyPanesReflow = pkgs.writers.writePython3Bin "kitty-panes-reflow" {} ''
    """Reflow a running kitty's panes into the canonical 2x2 grid.

    Usage: kitty-panes-reflow [--plan]
    """
    import fcntl
    import glob
    import json
    import os
    import subprocess
    import sys
    import traceback


    ${kittyInternalWindowPy}

    # Not a tunable: canonical_pairs() and plan_chunk() are written for exactly
    # these four slots.
    PANES_PER_TAB = 4

    # sys.executable, not a shell: kitty spawns the overlay with the desktop
    # session's PATH. It waits for one line, so Enter dismisses it (launch
    # --hold would leave a shell behind).
    NOTICE_PY = (
        "import sys\n"
        "print(sys.argv[1])\n"
        "try:\n"
        "    input()\n"
        "except BaseException:\n"
        "    pass\n"
    )


    def _answers(sock):
        """True when a live kitty is listening on `sock`."""
        r = subprocess.run(
            ["kitty", "@", "--to", sock, "ls"],
            capture_output=True, timeout=3,
        )
        return r.returncode == 0


    def find_socket():
        """The kitty to reflow. KITTY_LISTEN_ON wins outright.

        Deliberately unlike kitty-pane-add: a stale KITTY_LISTEN_ON
        does NOT fall through to the /tmp/kitty.sock-* glob. Adding a
        pane to the wrong kitty is a nuisance; rearranging every pane
        of the wrong kitty is destruction, and the glob is precisely
        the path by which a test harness would reach the user's live
        session.
        """
        env_sock = os.environ.get("KITTY_LISTEN_ON")
        if env_sock:
            return env_sock if _answers(env_sock) else None
        for f in sorted(glob.glob("/tmp/kitty.sock-*")):
            if _answers("unix:" + f):
                return "unix:" + f
        return None


    # Set once found, so a refusal raised deep in the plan can still be shown.
    # None on the --plan path.
    SOCK = None

    NOTICE_TITLE = "kitty-panes-reflow"


    def surface(msg):
        """Put `msg` where the user will actually see it.

        The only invocation the user makes is the ctrl+shift+r binding,
        which runs this command through `launch --type=background` --
        and kitty gives such a process no window and no pty. It is
        spawned with kitty's OWN stdout and stderr
        (boss.run_background_process, boss.py:2913 Popen with
        stdout/stderr defaulted), so everything printed goes to kitty's
        log. Measured under Xvfb against kitty 0.48.2: a background
        launch printing to both streams left the text in kitty's stderr
        log and in NO window -- `kitty @ get-text` over every window
        found none of it. Every refusal was therefore inaudible on the
        one path that matters, and a part-rebuilt layout came with no
        way to know why or what to do.

        An overlay over the window the user is looking at, so it lands
        where their eyes are even when the refusal is precisely that a
        DIFFERENT OS window took focus. It is marked as this module's
        own chrome (OWN_UI_ENV), so no snapshot restores it as a pane
        and no later reflow gives it a grid slot -- the same treatment
        kitty's own overlays get. Dismissed with Enter, so it does not
        leave a shell behind the way `launch --hold` would.

        Best-effort by construction: a refusal that cannot be shown is
        still printed and still a refusal.
        """
        if not SOCK:
            return
        body = msg + "\n\n[press Enter to dismiss]"
        try:
            subprocess.run(
                [
                    "kitty", "@", "--to", SOCK, "launch",
                    "--type=overlay", "--title", NOTICE_TITLE,
                    "--env", OWN_UI_ENV + "=1",
                    # `--` because the message is data: a line starting
                    # with a dash must not be read as an option.
                    "--", sys.executable, "-c", NOTICE_PY, body,
                ],
                check=False, timeout=5,
            )
        except (OSError, subprocess.SubprocessError):
            pass


    def ls(sock):
        out = subprocess.check_output(
            ["kitty", "@", "--to", sock, "ls"], text=True,
        )
        return json.loads(out)


    def rc(sock, *args):
        subprocess.run(["kitty", "@", "--to", sock, *args], check=True)


    def tab_panes(tab):
        """The tab's real panes, one per window GROUP, in group order.

        A pane is a GROUP, not a window. kitty puts an overlay into
        the SAME group as the window it covers -- the config-error
        window is built with overlay_for=<window id>
        (boss.py:2485-2494) and the close-confirmation `ask` kitten
        likewise -- and the splits tree is keyed by group id
        (tabs.py:1465 list_groups). So an overlay can never occupy a
        grid slot of its own, and a group holding nothing but kitty's
        own chrome is not a pane at all and is left exactly where it
        is. Same window_is_internal() predicate kitty-pane-add,
        kitty-session-convert and kitty-session-commit use, so none of
        the four can disagree about what a pane is.

        Falls back to one-pane-per-window for a payload with no
        `groups` key.
        """
        by_id = {w.get("id"): w for w in tab.get("windows", [])}
        panes = []
        groups = tab.get("groups")
        if groups:
            for g in groups:
                real = [
                    by_id[i] for i in g.get("windows", [])
                    if i in by_id and not window_is_internal(by_id[i])
                ]
                if real:
                    panes.append(
                        {"group": g.get("id"), "window": real[0]["id"]}
                    )
            return panes
        for w in tab.get("windows", []):
            if not window_is_internal(w):
                panes.append({"group": None, "window": w.get("id")})
        return panes


    def canonical_pairs(gids):
        """kitty's serialized splits tree for `gids` in slot order.

        Slot order is creation order: upper-left, upper-right,
        lower-left, lower-right. `horizontal` shows up only on the
        vertically-split pairs because Pair.serialize emits the key
        only when it is False (layout/splits.py:42-45) -- a tree
        compared against one that spells out `"horizontal": true`
        would never match anything kitty reports.
        """
        n = len(gids)
        if n <= 1:
            return {"one": gids[0]} if gids else {}
        if n == 2:
            return {"one": gids[0], "two": gids[1]}
        left = {"horizontal": False, "one": gids[0], "two": gids[2]}
        if n == 3:
            return {"one": left, "two": gids[1]}
        return {
            "one": left,
            "two": {"horizontal": False, "one": gids[1], "two": gids[3]},
        }


    def tree_shape(node):
        """A serialized Pair tree with its leaf identities erased.

        Leaf identity is dropped on purpose: reflow's contract is the
        GRID, not which pane sits in which cell, so a tab that already
        has the canonical shape must not be torn down merely to
        reorder it. `bias` is ignored for the same reason -- kitty
        serializes it only when the user has dragged a divider off
        centre (splits.py:46-47), and rebuilding would silently undo
        that.
        """
        if node is None:
            return None
        if not isinstance(node, dict):
            return "pane"
        return (
            bool(node.get("horizontal", True)),
            tree_shape(node.get("one")),
            tree_shape(node.get("two")),
        )


    def tree_leaves(node):
        if node is None:
            return []
        if not isinstance(node, dict):
            return [node]
        return tree_leaves(node.get("one")) + tree_leaves(node.get("two"))


    def tab_is_canonical(tab, panes):
        """True when this tab already holds the canonical grid."""
        if tab.get("layout") != "splits":
            # Only `splits` serializes `pairs`; any other layout is rebuilt.
            return False
        pairs = (tab.get("layout_state") or {}).get("pairs")
        if not isinstance(pairs, dict):
            return False
        gids = [p["group"] for p in panes]
        if None in gids:
            return False
        if sorted(tree_leaves(pairs)) != sorted(gids):
            # A slot holds something that is not one of this tab's panes
            # (a kitten opened as its own window): rebuild around it.
            return False
        if len(gids) == 1:
            # A lone pane looks the same in either root slot, so `{"two": g}`
            # counts too.
            return True
        return tree_shape(pairs) == tree_shape(canonical_pairs(gids))


    def pick_os_window(data):
        """The single OS window to reflow, or None when unsure.

        `kitty @ ls` returns a LIST of OS windows (boss.py:509
        list_os_windows) and `detach-window --target-tab new` creates
        its tab in the CURRENT one (boss.py:3338 ->
        current_os_window()), so reflowing a non-focused OS window
        would scatter its panes into the focused one. Refusing beats
        guessing. `is_focused` is empty when no window manager has
        assigned focus (a bare X server, e.g. under Xvfb), hence the
        is_active / last_focused fallbacks before the single-window
        one.
        """
        for key in ("is_focused", "is_active", "last_focused"):
            for osw in data:
                if osw.get(key):
                    return osw
        return data[0] if len(data) == 1 else None


    def focused_window(osw):
        """Id of the window the user is actually sitting in.

        Not a scan for `is_focused` over every window: kitty sets that
        flag on the active window of EVERY tab of the focused OS
        window (tabs.py:1064 -- `w is active_window` of its own tab,
        and the OS window is focused), so a naive scan picks whichever
        tab happens to come last.
        """
        tabs = osw.get("tabs", [])
        tab = next((t for t in tabs if t.get("is_focused")), None)
        if tab is None:
            tab = next((t for t in tabs if t.get("is_active")), None)
        if tab is None:
            return None
        for w in tab.get("windows", []):
            if w.get("is_focused") or w.get("is_active"):
                return w.get("id")
        return None


    def collect(osw):
        """[(tab, panes)] for every tab of `osw` holding a real pane."""
        out = []
        for tab in osw.get("tabs", []):
            panes = tab_panes(tab)
            if panes:
                out.append((tab, panes))
        return out


    def is_canonical(osw):
        """True when this OS window needs no work at all.

        Two conditions. The panes have to be DISTRIBUTED canonically
        --- full tabs of PANES_PER_TAB with the remainder last --- and
        each tab has to hold the canonical shape for its own count.
        Tabs holding no real pane are skipped rather than counted,
        which is what makes a second run after a reflow that left a
        chrome-only tab behind settle instead of oscillating.
        """
        entries = collect(osw)
        total = sum(len(p) for _, p in entries)
        if total == 0:
            return True
        full, rest = divmod(total, PANES_PER_TAB)
        want = [PANES_PER_TAB] * full + ([rest] if rest else [])
        if [len(p) for _, p in entries] != want:
            return False
        return all(tab_is_canonical(t, p) for t, p in entries)


    def plan_chunk(chunk):
        """Steps that rebuild one canonical tab out of `chunk`.

        Transcribed from the sequence measured against kitty 0.48.2.
        Every step RE-PARENTS an existing window, so no pane's process
        is ever killed or respawned:

          * `--target-tab new` makes an EMPTY tab -- new_tab(
            empty_tab=True), boss.py:3338 -- and moves the anchor into
            it. No shell is spawned.
          * `--target-tab id:T` is NOT an append. attach_windows ->
            Tab._add_window(location=None) ->
            add_non_overlay_window (layout/splits.py:629) splits along
            the default axis, anchored on the TARGET TAB'S ACTIVE
            window. That is why every detach is preceded by an
            explicit focus-window naming its anchor.
          * `layout_action rotate 90` flips `horizontal` on the pair
            holding the ACTIVE window (splits.py:780-798), turning the
            vsplit that was just made into the hsplit the lower row
            needs. It reads the tab's active group, NOT the command's
            --match, so the focus step before it is load bearing.

        Anchor windows, not tab ids: `--target-tab new` allocates an
        id that cannot be known when the plan is built, and kitty
        reallocates GROUP ids on every attach. Window ids are the only
        identifier that survives the whole sequence.
        """
        ul = chunk[0]["window"]
        # Focus the anchor before detaching it: `--target-tab new` builds its
        # tab in the current OS window, and focusing is what makes that window
        # current.
        steps = [["focus", ul], ["detach-new", ul], ["layout-splits", ul]]
        if len(chunk) > 1:
            steps += [["focus", ul], ["detach-to", chunk[1]["window"], ul]]
        if len(chunk) > 2:
            ll = chunk[2]["window"]
            steps += [
                ["focus", ul], ["detach-to", ll, ul],
                ["focus", ll], ["rotate"],
            ]
        if len(chunk) > 3:
            lr = chunk[3]["window"]
            steps += [
                ["focus", chunk[1]["window"]], ["detach-to", lr, ul],
                ["focus", lr], ["rotate"],
            ]
        # Level the rebuilt tab: tree_shape() ignores `bias`, so a lopsided tab
        # would never be noticed by a later run.
        steps += [["focus", ul], ["equalize"]]
        return steps


    def build_plan(data):
        """{os_window, noop, steps} for a `kitty @ ls` payload."""
        osw = pick_os_window(data)
        if osw is None:
            return None
        if is_canonical(osw):
            return {"os_window": osw.get("id"), "noop": True, "steps": []}
        panes = [p for _, ps in collect(osw) for p in ps]
        steps = []
        for i in range(0, len(panes), PANES_PER_TAB):
            steps += plan_chunk(panes[i:i + PANES_PER_TAB])
        focused = focused_window(osw)
        if focused is not None:
            # Detaches and anchor focuses move the cursor, so put the user
            # back.
            steps.append(["focus", focused])
        return {"os_window": osw.get("id"), "noop": False, "steps": steps}


    def locate(sock, wid):
        """(tab id, OS window id) currently holding window `wid`."""
        for osw in ls(sock):
            for tab in osw.get("tabs", []):
                for w in tab.get("windows", []):
                    if w.get("id") == wid:
                        return tab.get("id"), osw.get("id")
        return None, None


    def _resolve_tab(sock, anchor, target):
        tab, oswid = locate(sock, anchor)
        if tab is None:
            raise SystemExit(
                "kitty-panes-reflow: anchor window %s disappeared "
                "mid-reflow" % anchor
            )
        if oswid != target:
            raise SystemExit(
                "kitty-panes-reflow: anchor window %s now lives in OS "
                "window %s, not the %s this reflow planned against; "
                "stopping rather than rebuilding a window nobody asked "
                "about" % (anchor, oswid, target)
            )
        return tab


    def _require_os_window(sock, target):
        """Refuse unless the OS window kitty will act on is the one
        this reflow planned against.

        Two of the steps read AMBIENT state rather than their
        arguments. `detach-window --target-tab new` builds its tab in
        current_os_window() (boss.py:3325), and `action layout_action`
        lands on boss.active_window — `kitty @ action` cannot be
        pinned with --match, because rc/action.py sends the option as
        `match_window` while windows_for_match_payload only ever reads
        `match` (rc/base.py:381), so the flag is accepted and ignored.
        Every plan step is therefore preceded by a focus-window that
        MAKES the planned OS window current, and this checks that the
        focus actually took before the ambient command fires.
        A user alt-tabbing to a second kitty window, or a second
        reflow racing, is what it catches.

        Checked immediately before each ambient command rather than
        once up front: that is the only placement where it means
        anything, since focus can move between any two steps.
        """
        osw = pick_os_window(ls(sock))
        cur = osw.get("id") if osw else None
        if cur != target:
            raise SystemExit(
                "kitty-panes-reflow: OS window %s is current, not the "
                "%s this reflow planned against (another kitty window "
                "took focus, or the planned one is gone). Stopping: "
                "the layout is part-rebuilt, run it again to converge."
                % (cur, target)
            )


    def execute(sock, target, steps):
        for step in steps:
            op = step[0]
            if op == "focus":
                rc(sock, "focus-window", "--match=id:%d" % step[1])
            elif op == "detach-new":
                _require_os_window(sock, target)
                rc(sock, "detach-window", "--match=id:%d" % step[1],
                   "--target-tab", "new")
                # And the tab it made really is in the planned window.
                _resolve_tab(sock, step[1], target)
            elif op == "detach-to":
                tab = _resolve_tab(sock, step[2], target)
                rc(sock, "detach-window", "--match=id:%d" % step[1],
                   "--target-tab", "id:%d" % tab)
            elif op == "layout-splits":
                tab = _resolve_tab(sock, step[1], target)
                rc(sock, "goto-layout", "--match=id:%d" % tab, "splits")
            elif op == "rotate":
                _require_os_window(sock, target)
                rc(sock, "action", "layout_action", "rotate", "90")
            elif op == "equalize":
                _require_os_window(sock, target)
                rc(sock, "action", "layout_action", "equalize")
            else:
                raise SystemExit("unknown reflow step: " + repr(step))


    def lock_path():
        return os.path.join(
            os.environ.get(
                "XDG_CACHE_HOME",
                os.path.join(os.path.expanduser("~"), ".cache"),
            ),
            "kitty-session",
            "reflow.lock",
        )


    def take_lock():
        """Hold the reflow lock, or refuse to start.

        Two reflows interleaving would each plan against a topology
        the other is halfway through rebuilding, and both drive the
        same ambient focus that _require_os_window() is checking.
        Advisory flock, so a crashed run releases it with its process
        and there is no stale-lock age to guess at — and no timeout,
        so no tuned number enters the design.

        The handle is returned because closing it releases the lock:
        without a live reference CPython would drop it immediately.
        """
        path = lock_path()
        try:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            fh = open(path, "w")
        except OSError:
            # Nowhere to put a lock is not a reason to refuse the
            # reflow; it only means concurrent runs are unguarded.
            return None
        try:
            fcntl.flock(fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            fh.close()
            raise SystemExit(
                "kitty-panes-reflow: another reflow is already running; "
                "two of them interleaving would each rebuild the "
                "other's half-finished tabs"
            )
        return fh


    def run():
        if "--plan" in sys.argv:
            # Test-only seam: plan from kitty @ ls JSON on stdin without
            # touching any kitty.
            try:
                data = json.load(sys.stdin)
            except ValueError:
                print("--plan: stdin is not `kitty @ ls` JSON",
                      file=sys.stderr)
                sys.exit(1)
            plan = build_plan(data)
            if plan is None:
                print("--plan: cannot tell which OS window to reflow",
                      file=sys.stderr)
                sys.exit(1)
            json.dump(plan, sys.stdout)
            return

        # Locate kitty first only so a refusal can be shown (surface() needs
        # the socket). This sends only `ls`; the lock still precedes every
        # command that moves anything.
        global SOCK
        SOCK = find_socket()
        if not SOCK:
            # Nothing to reflow and nowhere to say so. stderr only.
            print("no live kitty", file=sys.stderr)
            sys.exit(1)

        lock = take_lock()
        if lock is not None:
            lock.write("%d\n" % os.getpid())
            lock.flush()

        plan = build_plan(ls(SOCK))
        if plan is None:
            raise SystemExit(
                "kitty-panes-reflow: several kitty OS windows are open "
                "and none of them is focused, so there is no way to "
                "tell which one to reflow. Focus the one you mean and "
                "run it again."
            )
        if plan["noop"]:
            # Issue nothing and show no overlay: this is meant to be safe to
            # fire on a hunch.
            print("layout is already canonical")
            return
        try:
            execute(SOCK, plan["os_window"], plan["steps"])
        except subprocess.CalledProcessError as err:
            # A pane closed between plan and step, or kitty refused. The layout
            # is part rebuilt, and a second run converges from where it
            # stopped.
            raise SystemExit(
                "kitty-panes-reflow: `%s` failed (rc %d); the layout is "
                "part-rebuilt, run it again"
                % (" ".join(err.cmd), err.returncode)
            )


    def main():
        """Every stop reaches the user, whatever raised it.

        The refusals are raised deep -- _require_os_window() and
        _resolve_tab() fire between two remote-control commands, from
        inside execute() -- and each one leaves the layout in a state
        the user has to be told about. Catching SystemExit here, rather
        than surfacing at each site, is what keeps that guarantee from
        depending on whoever adds the next refusal remembering to.

        The same argument applies to the exceptions nobody wrote a
        refusal for. execute() re-reads `kitty @ ls` between steps, so a
        kitty that answers with something json.loads() rejects raises
        JSONDecodeError from the middle of a half-rebuilt layout -- and
        a bare traceback on stderr goes to kitty's log, which is exactly
        the inaudible place surface() exists to get out of. So: same
        treatment, one line the user can act on, with the traceback
        still printed for whoever reads the log afterwards.

        Deliberately `Exception`, not `BaseException`: a ctrl-c or a
        SIGTERM is the user stopping this themselves, and does not need
        an overlay explaining itself back to them.
        """
        try:
            run()
        except SystemExit as exc:
            if isinstance(exc.code, str):
                surface(exc.code)
            raise
        except Exception as exc:
            traceback.print_exc()
            surface(
                "kitty-panes-reflow: stopped on an unexpected error "
                "(%s: %s); the layout may be part-rebuilt, run it again "
                "to converge." % (type(exc).__name__, exc)
            )
            raise SystemExit(1)


    if __name__ == "__main__":
        main()
  '';

  kittyRestoreSession = pkgs.writers.writePython3Bin "kitty-restore-session" {} ''
    """Restore kitty session from snapshot.json via kitty-pane-add."""
    import contextlib
    import fcntl
    import glob
    import json
    import os
    import re
    import secrets
    import shlex
    import shutil
    import stat
    import subprocess
    import sys
    import tempfile
    import time


    ${kittySessionTokenPy}

    ${kittyInternalWindowPy}

    ${kittyPane0LaunchPy}

    ${claudeSliceLaunchPy}

    def _remaining(deadline):
        return max(0.0, deadline - time.monotonic())


    def find_socket(timeout=30, deadline=None):
        if deadline is None:
            deadline = time.monotonic() + timeout
        while _remaining(deadline) > 0:
            candidates = []
            configured = os.environ.get("KITTY_LISTEN_ON")
            if configured:
                candidates.append(configured)
            candidates.extend(
                f"unix:{path}"
                for path in sorted(glob.glob("/tmp/kitty.sock-*"))
            )
            for socket in dict.fromkeys(candidates):
                try:
                    r = subprocess.run(
                        ["kitty", "@", "--to", socket, "ls"],
                        capture_output=True,
                        timeout=min(2.0, _remaining(deadline)),
                    )
                except subprocess.TimeoutExpired:
                    continue
                if r.returncode == 0:
                    return socket
            time.sleep(min(0.3, _remaining(deadline)))
        return None


    # Restore notice: a restored pane resumes a conversation whose processes,
    # background subagents included, are gone, and it cannot tell from its
    # transcript, so the notice fires on every restore. An agent is finished
    # only on a recorded type=assistant with stop_reason end_turn, never by
    # mtime, which clock steps defeat.

    AGENT_TAIL_BYTES = 262144
    AGENT_SCAN_BYTES = 4194304
    RESTORE_BUDGET_S = 3.0
    MAX_FILES_PER_AGENT = 12
    EDIT_TOOLS = ("Edit", "Write", "MultiEdit", "NotebookEdit")
    UUID_RE = re.compile(
        r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-"
        r"[0-9a-f]{4}-[0-9a-f]{12}$"
    )


    def clean_user_shell():
        """Open a shell without replaying any recorded command wrapper."""
        return [os.environ.get("SHELL") or "/bin/sh"]


    def is_bootstrap_launcher(cmdline):
        """True for a direct or pane-0-carried Codex bootstrap argv."""
        cmdline = cmdline or []
        return (
            len(cmdline) >= 2 and cmdline[1] == BOOTSTRAP_FLAG
        ) or (
            is_pane0_launcher(cmdline)
            and len(cmdline) >= 3
            and cmdline[2] == BOOTSTRAP_FLAG
        )


    def bootstrap_safe_argv(cmdline, expected_resume):
        """Validated safe argv carried beside a canonical Codex resume."""
        cmdline = cmdline or []
        if is_pane0_launcher(cmdline):
            if len(cmdline) != 5 or cmdline[2] != BOOTSTRAP_FLAG:
                return None
            resume_json, safe_json = cmdline[3:]
        else:
            if len(cmdline) != 4 or cmdline[1] != BOOTSTRAP_FLAG:
                return None
            resume_json, safe_json = cmdline[2:]
        try:
            resume = json.loads(resume_json)
            safe = json.loads(safe_json)
        except (TypeError, ValueError):
            return None
        if not (
            _is_argv(resume)
            and len(resume) == 3
            and os.path.basename(resume[0]) == "codex"
            and resume[1] == "resume"
            and UUID_RE.fullmatch(resume[2])
            and resume == expected_resume
            and _is_argv(safe)
        ):
            return None
        if is_pane0_launcher(safe) or is_bootstrap_launcher(safe):
            return None
        return safe


    def _last_record(path):
        """Last complete JSONL record of path, or None when unsure.

        Reads a bounded tail rather than the whole file: these run to
        hundreds of KB and this happens while panes wait to launch. A
        record larger than the window comes back unparseable, which the
        caller treats as unknown rather than as evidence.
        """
        try:
            size = os.path.getsize(path)
            with open(path, "rb") as fh:
                want = min(size, AGENT_TAIL_BYTES)
                fh.seek(size - want)
                blob = fh.read(want)
        except OSError:
            return None
        lines = [ln for ln in blob.split(b"\n") if ln.strip()]
        if not lines:
            return None
        try:
            return json.loads(lines[-1].decode("utf-8", "replace"))
        except ValueError:
            return None


    def _is_orphaned(rec):
        """True when rec is not a clean end_turn completion."""
        if not isinstance(rec, dict):
            return False
        if rec.get("type") != "assistant":
            return True
        msg = rec.get("message")
        if not isinstance(msg, dict):
            return True
        return msg.get("stop_reason") != "end_turn"


    def _edited_paths(path, deadline):
        """Files this agent's OWN edit tool calls named, first-use order.

        Attribution is exact rather than inferred: the record lives in
        the agent's own transcript, so a file touched by the main session
        or by a sibling agent cannot appear here. That is the whole point
        — a resumed session needs to know which edits are unowned, and a
        git diff cannot tell it who made them.

        Bash-mediated writes DO NOT appear: in a 40-transcript sample
        there were 956 Bash calls against 91 edit-tool calls, so shell
        redirection and `git add` leave nothing to attribute. The per-cwd
        git summary is what covers those.

        Scans forward with a byte cap and the shared deadline; a
        transcript too large or too slow yields a short list rather than
        a late restore.
        """
        out = []
        seen = set()
        try:
            with open(path, "r", errors="replace") as fh:
                read = 0
                for ln in fh:
                    read += len(ln)
                    if read > AGENT_SCAN_BYTES or time.time() > deadline:
                        break
                    # Most records cannot match; skipping their json.loads is
                    # the whole time budget.
                    if '"tool_use"' not in ln:
                        continue
                    try:
                        rec = json.loads(ln)
                    except ValueError:
                        continue
                    msg = rec.get("message")
                    if not isinstance(msg, dict):
                        continue
                    content = msg.get("content")
                    if not isinstance(content, list):
                        continue
                    for blk in content:
                        if not isinstance(blk, dict):
                            continue
                        if blk.get("type") != "tool_use":
                            continue
                        if blk.get("name") not in EDIT_TOOLS:
                            continue
                        inp = blk.get("input")
                        if not isinstance(inp, dict):
                            continue
                        fp = inp.get("file_path") or inp.get("notebook_path")
                        if isinstance(fp, str) and fp and fp not in seen:
                            seen.add(fp)
                            out.append(fp)
        except OSError:
            return out
        return out


    def _dirty_counts(work_dir, deadline):
        """(changed, staged) from git porcelain, or None when unknown."""
        if not work_dir or time.time() > deadline:
            return None
        try:
            r = subprocess.run(
                ["git", "-C", work_dir, "status", "--porcelain"],
                capture_output=True, timeout=3, text=True,
            )
        except (OSError, subprocess.SubprocessError):
            return None
        if r.returncode != 0:
            return None
        rows = [x for x in r.stdout.split("\n") if x.strip()]
        staged = sum(1 for x in rows if x[:1] not in (" ", "?"))
        return (len(rows), staged)


    def _orphans(proj_dir, sid, deadline):
        """[(name, cwd, branch, [edited paths])] for this session.

        Scoping is by session IDENTITY, not recency: the transcripts live
        under the spawning session, so agents belonging to other sessions
        are excluded by construction rather than by an age cap. On this
        host 19 of 196 transcripts look orphaned, the oldest ~2900h --
        an age cap would have been the wrong axis and a noisy one.
        """
        if not proj_dir or not sid:
            return []
        pattern = os.path.join(
            proj_dir, sid, "subagents", "agent-*.jsonl"
        )
        found = []
        for path in sorted(glob.glob(pattern)):
            if time.time() > deadline:
                break
            rec = _last_record(path)
            if rec is None or not _is_orphaned(rec):
                continue
            name = os.path.basename(path)
            name = name.removeprefix("agent-").removesuffix(".jsonl")
            found.append((
                name, rec.get("cwd"), rec.get("gitBranch"),
                _edited_paths(path, deadline),
            ))
        return found


    def restore_notice(proj_dir, sid, cwd=None):
        """Recovery-note content written for every restored Claude pane.

        Unconditional on purpose: the point is to kick the resumed
        session back into the work, and it has no other way to learn its
        processes are gone. A notice that only fired on orphans would be
        absent exactly when the session had to reconstruct state for some
        other reason.
        """
        deadline = time.time() + RESTORE_BUDGET_S
        found = _orphans(proj_dir, sid, deadline)
        parts = [
            "This pane was restored by kitty after the previous Claude "
            "Code process exited. Any background subagents this session "
            "started died with it; their file edits did not."
        ]
        dirs = []
        if cwd:
            dirs.append(cwd)
        if found:
            parts.append(
                str(len(found)) + " subagent(s) have no completion "
                "record, so they were cut off mid-run rather than "
                "finishing:"
            )
            for name, work_dir, branch, edited in found:
                line = "  - " + name
                if work_dir:
                    line += " (cwd " + work_dir
                    if branch:
                        line += ", branch " + branch
                    line += ")"
                parts.append(line)
                if edited:
                    shown = edited[:MAX_FILES_PER_AGENT]
                    parts.append(
                        "      edited " + str(len(edited)) + " file(s):"
                    )
                    for fp in shown:
                        parts.append("        " + fp)
                    if len(edited) > len(shown):
                        parts.append(
                            "        ... and "
                            + str(len(edited) - len(shown)) + " more"
                        )
                else:
                    parts.append(
                        "      no edit-tool calls recorded (it may still "
                        "have written via shell)"
                    )
                if work_dir and work_dir not in dirs:
                    dirs.append(work_dir)
        else:
            parts.append("No subagent of this session was left mid-run.")
        for work_dir in dirs:
            counts = _dirty_counts(work_dir, deadline)
            if counts is None:
                continue
            changed, staged = counts
            if not changed:
                parts.append("  " + work_dir + ": clean tree.")
                continue
            parts.append(
                "  " + work_dir + ": " + str(changed)
                + " changed file(s), " + str(staged) + " staged. "
                "Includes anything written via shell, which is not "
                "attributable to an agent."
            )
        parts.append(
            "Detached `systemd-run --user` units DO survive this "
            "boundary, unlike subagents, and may have finished or failed "
            "while the session was gone. `systemctl --user list-units` "
            "and any sentinel log they were writing hold the result."
        )
        parts.append(
            "Anything above, and anything the transcript describes as in "
            "flight, is a claim about the past. Establish current state "
            "from the filesystem before continuing that work or "
            "describing its status, then pick the work back up."
        )
        return "\n".join(parts)


    def _resume_cmd(claude, sid, proj_dir, cwd=None):
        """Canonical Claude resume argv; recovery context is a note."""
        return [claude, "--resume", sid]


    def maybe_resume_claude(
        cmd, shell_cmd, cwd, session_id, reserved_sids, used_sids
    ):
        """If cmd is the claude-code CLI, rewrite to resume the correct
        session. Prefers the per-pane session_id captured at snapshot
        time (TSV populated by the SessionStart hook
        claude-kitty-pane-record, keyed by kitty window id and joined in
        by kitty-session-enrich).

        Fallback is latest-by-mtime in the cwd's project dir, BUT skips
        any sid already claimed by a sibling pane in this restore. Two
        same-cwd panes both losing their per-pane sid (because their
        SessionStart hook hadn't fired before the snapshot tick that
        captured them) is the canonical wrong-collide scenario this
        guard prevents — one pane took the snapshot sid, the other one
        falling back to latest-by-mtime would otherwise pick that same
        sid (latest === sibling's freshly-touched jsonl). When every
        candidate is claimed, return cmd unchanged → claude launches
        fresh rather than wrong-resume. Losing one pane's resume is
        recoverable; merging two panes onto one session corrupts both.

        Mutates `used_sids` with the sid this pane ends up using.
        """
        # Unwrap first: a snapshot taken after a restore records the
        # claude-egress launcher as the pane's command, and the session
        # to resume is decided by the claude argv inside it.
        if not _is_claude(cmd):
            return cmd
        cmd = unwrap_slice(cmd)
        proj_dir = None
        if cwd:
            encoded = re.sub(r"[^a-zA-Z0-9]", "-", cwd)
            proj_dir = os.path.expanduser(f"~/.claude/projects/{encoded}")
        if session_id and proj_dir and os.path.isfile(
            os.path.join(proj_dir, f"{session_id}.jsonl")
        ):
            if session_id in used_sids:
                return shell_cmd
            used_sids.add(session_id)
            return _resume_cmd(cmd[0], session_id, proj_dir, cwd)
        if not proj_dir or not os.path.isdir(proj_dir):
            return cmd
        sessions = [
            (f, os.path.getmtime(os.path.join(proj_dir, f)))
            for f in os.listdir(proj_dir)
            if f.endswith(".jsonl")
        ]
        if not sessions:
            return cmd
        sessions.sort(key=lambda t: t[1], reverse=True)
        for fname, _mtime in sessions:
            candidate = fname.removesuffix(".jsonl")
            if candidate in reserved_sids or candidate in used_sids:
                continue
            used_sids.add(candidate)
            return _resume_cmd(cmd[0], candidate, proj_dir, cwd)
        return cmd


    def maybe_resume_codex(cmd, shell_cmd, session_id, used_sids):
        """Return an exact canonical Codex resume, or the pane's shell.

        Codex has no cwd-based fallback: without the exact snapshot thread
        id, guessing can merge two panes. Old launch flags are intentionally
        discarded rather than replayed around `resume`.
        """
        if not _is_codex(cmd):
            return cmd
        inner = unwrap_launchers(cmd)
        if not isinstance(session_id, str) or not UUID_RE.match(session_id):
            return shell_cmd
        if session_id in used_sids:
            return shell_cmd
        used_sids.add(session_id)
        return [inner[0], "resume", session_id]


    def codex_restore_notice(cwd):
        """Recovery boundary for a resumed Codex thread."""
        parts = [
            "This pane was restored by kitty after its prior process tree "
            "ended. Any workers or subprocesses from before restore are no "
            "longer running unless they were independently detached.",
            f"Working directory: {cwd or '(unknown)'}.",
        ]
        deadline = time.time() + RESTORE_BUDGET_S
        counts = _dirty_counts(cwd, deadline)
        if counts is not None:
            changed, staged = counts
            parts.append(
                f"Git working tree: {changed} changed file(s), "
                f"{staged} staged."
            )
        else:
            parts.append(
                "Git status unavailable (not a Git working tree or status "
                "probe failed)."
            )
        parts.append(
            "Treat transcript claims about in-flight work as historical. "
            "Verify filesystem and process state before continuing."
        )
        return "\n".join(parts)


    # Pane-0 transport. Recovery context is not argv: emit_stub writes it to a
    # private state file, sets KITTY_RESTORE_NOTE to that path and records the
    # agent argv in pane0_path(). SessionStart checks that its kitty window
    # exists and types the unsent draft "Read $KITTY_RESTORE_NOTE." once, with
    # no newline. The argv stays on the launch line too, so kitty's record of
    # pane 0's cmdline unwraps to the real command.

    def cache_dir():
        base = os.environ.get(
            "XDG_CACHE_HOME",
            os.path.join(os.path.expanduser("~"), ".cache"),
        )
        return os.path.join(base, "kitty-session")


    @contextlib.contextmanager
    def restore_transaction_lock():
        """Use the wrapper's inherited lock, or acquire it directly."""
        directory = cache_dir()
        os.makedirs(directory, mode=0o700, exist_ok=True)
        os.chmod(directory, 0o700)
        path = os.path.join(directory, "restore.lock")
        own_fd = None
        fd = 8
        try:
            inherited = os.fstat(fd)
            target = os.stat(path)
            if (inherited.st_dev, inherited.st_ino) != (
                target.st_dev, target.st_ino
            ):
                raise OSError("fd 8 is not restore.lock")
        except OSError:
            own_fd = os.open(path, os.O_WRONLY | os.O_CREAT, 0o600)
            fd = own_fd
            fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            yield
        finally:
            if own_fd is not None:
                fcntl.flock(own_fd, fcntl.LOCK_UN)
                os.close(own_fd)


    def pane0_path():
        return os.path.join(cache_dir(), "pane0-launch.json")


    def stub_path():
        """Where kitty's `--session` stub is written.

        In the user's own cache dir, beside pane0-launch.json, NOT at
        a fixed name in world-writable /tmp. kitty runs the launch
        directives in this file, so it is a program: a predictable
        /tmp path let anyone on the host pre-create it, or plant a
        symlink at the name _write_atomic writes through.

        Still overridable, so a test can drive emit_stub without going
        near the live session's stub. The wrapper in home/kitty.nix
        reads the same variable with the same default, and
        tests/kitty-scripts.nix phase H2 asserts the two agree.
        """
        return os.environ.get(
            "KITTY_STUB_PATH", os.path.join(cache_dir(), "stub-session")
        )


    def note_dir_path():
        base = os.environ.get(
            "XDG_STATE_HOME",
            os.path.join(os.path.expanduser("~"), ".local", "state"),
        )
        path = os.path.abspath(os.path.join(base, "claude", "kitty-restore"))
        # kitty's session parser expands $variables and splits on Python's
        # full splitlines alphabet. Such a path cannot be transported
        # byte-for-byte in a one-line --env token, so it is untrusted.
        if "$" in path or LINEBREAKS.search(path):
            return None
        return path


    def prepare_note_dir():
        """Create the private note directory, refusing symlink roots."""
        path = note_dir_path()
        if path is None:
            return None
        parent = os.path.dirname(path)
        try:
            if os.path.lexists(parent) and os.path.islink(parent):
                return None
            os.makedirs(parent, mode=0o700, exist_ok=True)
            if os.path.lexists(path) and os.path.islink(path):
                return None
            os.makedirs(path, mode=0o700, exist_ok=True)
            if os.path.islink(path) or not os.path.isdir(path):
                return None
            os.chmod(path, 0o700)
        except OSError:
            return None
        return path


    def _self_exe():
        """Absolute path to this script, for the stub's launch line.

        kitty parses the session file before any login shell has run,
        so a bare name is not guaranteed to resolve. argv[0] is the
        store path the wrapper invoked; PATH lookup is the fallback.
        """
        cand = sys.argv[0]
        if cand and os.sep in cand:
            return os.path.realpath(cand)
        return (
            shutil.which("kitty-restore-session") or "kitty-restore-session"
        )


    def pane_cmd(win):
        """Resolve the command a restored pane should be launched with.

        Stable Kitty argv wins, including known Claude zombie recovery.
        Otherwise exact recorded kind filters live roots; an untyped mixed
        list fails safe instead of guessing by PID order. Pane-0 launchers
        are unwrapped before either selection or fallback.
        """
        fg = win.get("foreground_processes") or []
        kind, cl = select_pane_agent(win, _snapshot_agent_kind(win))
        if cl:
            if kind == "claude":
                sid = win.get("claude_session_id")
                if isinstance(sid, str) and UUID_RE.fullmatch(sid):
                    return [unwrap_launchers(cl)[0], "--resume", sid]
                return cl
            if kind == "codex":
                sid = win.get("codex_session_id")
                if isinstance(sid, str) and UUID_RE.fullmatch(sid):
                    return [unwrap_launchers(cl)[0], "resume", sid]
                # Keep owner type until load_panes(): maybe_resume_codex
                # degrades a missing/invalid id to this pane's validated
                # recorded shell, not a process-wide default shell.
                return cl
        wc = unwrap_pane0(win.get("cmdline") or [])
        if wc and not _is_agent_executable(wc):
            return wc
        first = (fg[0].get("cmdline") or []) if fg else []
        if first and not _is_agent_executable(first):
            return first
        return clean_user_shell()


    def load_panes():
        snap_path = os.path.join(cache_dir(), "snapshot.json")
        if not os.path.exists(snap_path) or os.path.getsize(snap_path) == 0:
            return []
        with open(snap_path) as fh:
            snap = json.load(fh)
        # Seed reserved Claude ids before resolving any fallback, so an
        # un-enriched same-cwd pane cannot grab a sibling's exact id via
        # latest-by-mtime before that sibling is visited.
        reserved_claude_sids = set()
        for osw in snap:
            for tab in osw.get("tabs", []):
                for win in tab.get("windows", []):
                    sid = win.get("claude_session_id")
                    if isinstance(sid, str) and UUID_RE.match(sid):
                        reserved_claude_sids.add(sid)
        used_claude_sids = set()
        used_codex_sids = set()
        panes = []
        for osw in snap:
            for tab in osw.get("tabs", []):
                for win in tab.get("windows", []):
                    # Skip kitty's own chrome; a snapshot tick can catch
                    # a close confirmation open.
                    if window_is_internal(win):
                        continue
                    cmd = pane_cmd(win)
                    cwd = win.get("cwd")
                    raw_wc = win.get("cmdline") or []
                    wc = unwrap_pane0(raw_wc)
                    if is_bootstrap_launcher(raw_wc):
                        shell_cmd = ["/bin/sh"]
                    elif wc and not _is_agent_executable(wc):
                        shell_cmd = wc
                    else:
                        shell_cmd = clean_user_shell()
                    kind = _agent_kind(cmd)
                    if kind == "claude":
                        cmd = maybe_resume_claude(
                            cmd, shell_cmd, cwd,
                            win.get("claude_session_id"),
                            reserved_claude_sids, used_claude_sids,
                        )
                    elif kind == "codex":
                        cmd = maybe_resume_codex(
                            cmd, shell_cmd, win.get("codex_session_id"),
                            used_codex_sids,
                        )
                        if is_bootstrap_launcher(raw_wc):
                            shell_cmd = (
                                bootstrap_safe_argv(raw_wc, cmd)
                                or ["/bin/sh"]
                            )
                    panes.append({
                        "cwd": cwd,
                        "title": win.get("title", ""),
                        "cmd": cmd,
                        "agent_kind": kind if _agent_kind(cmd) else None,
                        "shell_cmd": shell_cmd,
                    })
        return panes


    def _fsync_directory(directory, event):
        """Make one directory-entry transition durable before returning."""
        if (
            os.environ.get("KITTY_RESTORE_TEST") == "1"
            and os.environ.get("KITTY_RESTORE_TEST_FAIL_DIR_FSYNC") == event
        ):
            raise OSError(
                f"injected directory fsync failure for {event}"
            )
        directory_fd = os.open(
            directory,
            os.O_RDONLY | os.O_CLOEXEC
            | getattr(os, "O_DIRECTORY", 0)
            | getattr(os, "O_NOFOLLOW", 0),
        )
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)


    def _write_atomic(path, text):
        """Atomically replace `path` using a unique private temp file.

        mkstemp avoids the predictable `path + ".tmp"` name an attacker
        could pre-plant as a symlink. Refuse an existing leaf symlink rather
        than replacing it: recovery files are fail-closed metadata, and a
        pre-planted final path must not be accepted as ordinary state. 0600
        because these files hold recovery context or launch metadata.
        """
        parent = os.path.dirname(path) or "."
        if os.path.lexists(path) and os.path.islink(path):
            raise OSError(f"refusing symlink target: {path}")
        fd, tmp = tempfile.mkstemp(
            dir=parent, prefix="." + os.path.basename(path) + "."
        )
        try:
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "w") as fh:
                fd = -1
                fh.write(text)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, path)
            os.chmod(path, 0o600)
            _fsync_directory(parent, "write:" + os.path.basename(path))
        finally:
            if fd >= 0:
                os.close(fd)
            try:
                os.unlink(tmp)
            except FileNotFoundError:
                tmp = ""


    def _read_regular(path):
        """Read a private regular file without following its final leaf."""
        info = os.lstat(path)
        if not stat.S_ISREG(info.st_mode):
            raise OSError(f"refusing non-regular recovery file: {path}")
        fd = os.open(
            path,
            os.O_RDONLY | os.O_CLOEXEC | getattr(os, "O_NOFOLLOW", 0),
        )
        with os.fdopen(fd) as source:
            return source.read()


    def _note_text(pane):
        kind = pane.get("agent_kind")
        if kind == "codex":
            return codex_restore_notice(pane.get("cwd"))
        if kind != "claude":
            return None
        cmd = unwrap_launchers(pane["cmd"])
        cwd = pane.get("cwd")
        if len(cmd) >= 3 and cmd[1] == "--resume":
            sid = cmd[2]
            encoded = re.sub(r"[^a-zA-Z0-9]", "-", cwd or "")
            proj_dir = os.path.expanduser(f"~/.claude/projects/{encoded}")
            return restore_notice(proj_dir, sid, cwd)
        return (
            "This pane was restored by kitty after its prior process tree "
            "ended. No exact Claude session was safe to resume, so this is "
            "a fresh session. Verify filesystem and process state before "
            "continuing."
        )


    def _binding(pane, ordinal, note_path):
        kind = pane.get("agent_kind")
        cmd = unwrap_launchers(pane.get("cmd") or [])
        if kind == "claude":
            session_id = (
                cmd[2]
                if len(cmd) >= 3
                and cmd[1] == "--resume"
                and UUID_RE.fullmatch(cmd[2])
                else None
            )
        elif kind == "codex" and len(cmd) == 3 and cmd[1] == "resume":
            session_id = cmd[2]
        else:
            return None
        if kind == "codex" and not UUID_RE.fullmatch(session_id):
            return None
        return {
            "ordinal": ordinal,
            "kind": kind,
            "session_id": session_id,
            "cwd": pane.get("cwd"),
            "note_path": note_path,
            "resume_argv": cmd,
            "safe_shell_argv": pane.get("shell_cmd") or ["/bin/sh"],
        }


    def _remove_state_entry(path):
        """Remove one recovery artifact without following a leaf symlink."""
        parent = os.path.dirname(path) or "."
        if os.path.isdir(path) and not os.path.islink(path):
            shutil.rmtree(path)
        else:
            os.unlink(path)
        _fsync_directory(parent, "cleanup")


    def _reconcile_generation_state(root):
        """Make stale sends honest and remove non-generation leftovers."""
        previous = None
        try:
            candidate = _read_regular(os.path.join(root, "current")).strip()
            if re.fullmatch(r"generation-[0-9a-f]{32}", candidate):
                previous = candidate
        except OSError:
            previous = None

        for name in os.listdir(root):
            path = os.path.join(root, name)
            if re.fullmatch(r"generation-[0-9a-f]{32}", name):
                if not os.path.isdir(path) or os.path.islink(path):
                    _remove_state_entry(path)
                    continue
                for marker in os.listdir(path):
                    if not re.fullmatch(
                        r"pane-[1-9][0-9]*[.]md[.]sending", marker
                    ):
                        continue
                    sending = os.path.join(path, marker)
                    uncertain = sending[:-len("sending")] + "uncertain"
                    if os.path.lexists(uncertain):
                        _remove_state_entry(sending)
                    else:
                        os.replace(sending, uncertain)
                        os.chmod(uncertain, 0o600)
                        _fsync_directory(path, "draft-reconcile")
            elif name.startswith(".generation-"):
                _remove_state_entry(path)
            elif re.fullmatch(r"pane-[1-9][0-9]*[.]md.*", name):
                _remove_state_entry(path)
        return previous


    def _retain_generations(root, active, previous):
        keep = {active}
        if previous and previous != active:
            keep.add(previous)
        for name in os.listdir(root):
            if (
                re.fullmatch(r"generation-[0-9a-f]{32}", name)
                and name not in keep
            ):
                _remove_state_entry(os.path.join(root, name))


    def _write_restore_guard(root, token, stage):
        _write_atomic(
            os.path.join(root, "restore-incomplete"),
            json.dumps({"generation": token, "stage": stage}, sort_keys=True)
            + "\n",
        )


    def _read_restore_guard(root):
        payload = json.loads(_read_regular(
            os.path.join(root, "restore-incomplete")
        ))
        if not isinstance(payload, dict):
            raise OSError("restore guard is not an object")
        return payload


    def _require_restore_guard(root, token):
        payload = _read_restore_guard(root)
        if payload.get("generation") != token:
            raise OSError("restore guard generation changed")
        return payload


    def _begin_restore_guard():
        root = prepare_note_dir()
        if root is None:
            raise OSError("unsafe recovery root")
        token = "generation-" + secrets.token_hex(16)
        _write_restore_guard(root, token, "planned")
        # The new durable guard supersedes the previous restore's
        # clearing-receipt pair. Reconciled only after publishing it, so a
        # cleanup failure still blocks the saver.
        for name in ("restore-complete", "restore-clearing"):
            path = os.path.join(root, name)
            if os.path.lexists(path):
                _remove_state_entry(path)
        return root, token


    def publish_generation(panes, token):
        """Stage a complete private recovery generation, then publish it."""
        root = prepare_note_dir()
        if root is None:
            return None
        if not re.fullmatch(r"generation-[0-9a-f]{32}", token or ""):
            print(
                "kitty-restore-session: invalid planned generation token",
                file=sys.stderr,
            )
            return None
        try:
            # The wrapper or direct --emit-stub entrypoint wrote this exact
            # planned token immediately after locking. Never fall back through
            # current after a failed publication from a different generation.
            _require_restore_guard(root, token)
            _write_restore_guard(root, token, "reconciling")
            if (
                os.environ.get("KITTY_RESTORE_TEST") == "1"
                and os.environ.get(
                    "KITTY_RESTORE_TEST_FAIL_PUBLICATION"
                ) == "reconcile"
            ):
                raise OSError(
                    "injected publication reconciliation failure"
                )
            previous = _reconcile_generation_state(root)
        except OSError as error:
            print(
                "kitty-restore-session: could not begin restore generation: "
                f"{error}",
                file=sys.stderr,
            )
            return None
        final_dir = os.path.join(root, token)
        temp_dir = tempfile.mkdtemp(prefix="." + token + ".tmp-", dir=root)
        os.chmod(temp_dir, 0o700)
        timeout = 30.0
        if os.environ.get("KITTY_RESTORE_TEST") == "1":
            try:
                timeout = float(
                    os.environ.get("KITTY_RESTORE_TIMEOUT_SECONDS", 30)
                )
            except ValueError:
                timeout = 30.0
        if not (0.05 <= timeout <= 300.0):
            timeout = 30.0
        deadline = time.monotonic() + timeout
        manifest = {
            "generation": token,
            "deadline_monotonic": deadline,
            "panes": {},
        }
        try:
            for ordinal, pane in enumerate(panes, start=1):
                if pane.get("agent_kind") not in {"claude", "codex"}:
                    continue
                final_note = os.path.join(final_dir, f"pane-{ordinal}.md")
                entry = _binding(pane, ordinal, final_note)
                text = _note_text(pane)
                if entry is None or text is None:
                    raise OSError("agent pane lacks an exact recovery binding")
                _write_atomic(
                    os.path.join(temp_dir, f"pane-{ordinal}.md"), text + "\n"
                )
                _write_atomic(
                    os.path.join(temp_dir, f"pane-{ordinal}.md.pending"),
                    "pending\n",
                )
                manifest["panes"][str(ordinal)] = entry

            _write_atomic(
                os.path.join(temp_dir, "manifest.json"),
                json.dumps(manifest, sort_keys=True) + "\n",
            )
            if panes:
                pane0 = panes[0]
                binding = manifest["panes"].get("1")
                _write_atomic(
                    os.path.join(temp_dir, "pane0-launch.json"),
                    json.dumps({
                        "generation": token,
                        "ordinal": 1,
                        "binding": binding,
                        "cwd": pane0.get("cwd"),
                        "title": pane0.get("title", ""),
                        "cmd": slice_launch(pane0.get("cmd") or []),
                    }, sort_keys=True) + "\n",
                )
            os.rename(temp_dir, final_dir)
            _fsync_directory(root, "generation-publish")
            temp_dir = None
            _write_atomic(os.path.join(root, "current"), token + "\n")
            _retain_generations(root, token, previous)
            _write_restore_guard(root, token, "launching")
            return final_dir, manifest
        except (OSError, TypeError, ValueError) as error:
            print(
                f"kitty-restore-session: could not publish recovery "
                f"generation: {error}",
                file=sys.stderr,
            )
            return None
        finally:
            if temp_dir is not None:
                shutil.rmtree(temp_dir, ignore_errors=True)


    def _active_generation_path():
        root = note_dir_path()
        if root is None or os.path.islink(root) or not os.path.isdir(root):
            raise OSError("unsafe recovery root")
        current = _read_regular(os.path.join(root, "current")).strip()
        if not re.fullmatch(r"generation-[0-9a-f]{32}", current):
            raise OSError("malformed active generation")
        generation = os.path.join(root, current)
        info = os.lstat(generation)
        if not stat.S_ISDIR(info.st_mode):
            raise OSError("active generation is not a real directory")
        return current, generation


    def load_active_generation():
        current, generation = _active_generation_path()
        manifest = json.loads(_read_regular(
            os.path.join(generation, "manifest.json")
        ))
        if not isinstance(manifest, dict):
            raise OSError("manifest is not an object")
        if manifest.get("generation") != current:
            raise OSError("manifest generation mismatch")
        if not isinstance(manifest.get("panes"), dict):
            raise OSError("manifest panes is not an object")
        return current, generation, manifest


    def _argv_json(value):
        try:
            argv = json.loads(value)
        except (TypeError, ValueError):
            return None
        if (
            not isinstance(argv, list)
            or not argv
            or not all(isinstance(arg, str) for arg in argv)
        ):
            return None
        return argv


    def _is_argv(value):
        return (
            isinstance(value, list)
            and bool(value)
            and all(isinstance(arg, str) for arg in value)
        )


    def _receipt(generation, entry, state):
        if generation is None or entry is None:
            raise ValueError("receipt target is unavailable")
        ordinal = entry.get("ordinal")
        if not isinstance(ordinal, int) or ordinal < 1:
            raise ValueError("receipt ordinal is invalid")
        _write_atomic(
            os.path.join(generation, f"pane-{ordinal}.bootstrap-{state}"),
            state + "\n",
        )
        directory_fd = os.open(
            generation,
            os.O_RDONLY | os.O_CLOEXEC
            | getattr(os, "O_DIRECTORY", 0)
            | getattr(os, "O_NOFOLLOW", 0),
        )
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)


    def _test_trace(event):
        path = os.environ.get("KITTY_RESTORE_TEST_TRACE")
        if os.environ.get("KITTY_RESTORE_TEST") != "1" or not path:
            return
        with open(path, "a") as trace:
            trace.write(event + "\n")
            trace.flush()
            os.fsync(trace.fileno())


    def _exec_safe(argv):
        if argv:
            try:
                os.execvp(argv[0], argv)
            except OSError as error:
                print(
                    "kitty-restore-session: could not exec recorded safe "
                    f"shell; opening /bin/sh: {error}",
                    file=sys.stderr,
                )
        os.execvp("/bin/sh", ["/bin/sh"])


    def bootstrap(resume_json, safe_json, pane_zero=False):
        """Bind a restored Codex pane from inside Kitty, then exec it."""
        resume = _argv_json(resume_json)
        carried_safe = _argv_json(safe_json)
        safe = ["/bin/sh"]
        generation = None
        manifest = None
        entry = None
        receipt_target = None
        try:
            active, generation = _active_generation_path()
            token = os.environ.get("KITTY_RESTORE_BOOTSTRAP")
            ordinal_text = os.environ.get("KITTY_RESTORE_ORDINAL")
            note = os.environ.get("KITTY_RESTORE_NOTE")
            deadline_text = os.environ.get("KITTY_RESTORE_DEADLINE_MONOTONIC")
            window_id = os.environ.get("KITTY_WINDOW_ID")
            if token != active:
                raise ValueError("stale bootstrap generation")
            if not ordinal_text or not re.fullmatch(r"[1-9][0-9]*", ordinal_text):
                raise ValueError("bootstrap ordinal is invalid")
            ordinal = int(ordinal_text)

            manifest = json.loads(_read_regular(
                os.path.join(generation, "manifest.json")
            ))
            if not isinstance(manifest, dict):
                raise ValueError("manifest is not an object")
            if manifest.get("generation") != active:
                raise ValueError("manifest generation mismatch")
            panes = manifest.get("panes")
            if not isinstance(panes, dict):
                raise ValueError("manifest panes is not an object")
            if str(ordinal) not in panes:
                raise ValueError("manifest has no entry for bootstrap ordinal")
            candidate = panes[str(ordinal)]
            if not isinstance(candidate, dict):
                raise ValueError("manifest pane entry is not an object")
            if (
                candidate.get("ordinal") != ordinal
                or candidate.get("kind") != "codex"
                or not isinstance(candidate.get("session_id"), str)
                or not UUID_RE.fullmatch(candidate["session_id"])
                or not isinstance(candidate.get("cwd"), str)
                or not os.path.isabs(candidate["cwd"])
                or not isinstance(candidate.get("note_path"), str)
                or candidate["note_path"] != os.path.join(
                    generation, f"pane-{ordinal}.md"
                )
                or not _is_argv(candidate.get("resume_argv"))
                or candidate["resume_argv"] != [
                    candidate["resume_argv"][0],
                    "resume",
                    candidate["session_id"],
                ]
                or not _is_argv(candidate.get("safe_shell_argv"))
            ):
                raise ValueError("manifest Codex binding is malformed")

            # The active token, ordinal, and structurally valid entry establish
            # the receipt target and its safe fallback. The independently
            # carried argv must still match before Codex itself may run.
            entry = candidate
            receipt_target = entry
            safe = entry["safe_shell_argv"]
            if resume != candidate["resume_argv"]:
                raise ValueError("bootstrap resume argv mismatch")
            if carried_safe != candidate["safe_shell_argv"]:
                raise ValueError("bootstrap safe-shell argv mismatch")

            if note != entry["note_path"]:
                raise ValueError("bootstrap note mismatch")
            deadline = float(deadline_text)
            if deadline != manifest.get("deadline_monotonic"):
                raise ValueError("bootstrap deadline mismatch")
            if time.monotonic() >= deadline:
                raise ValueError("bootstrap deadline expired")
            if not window_id or not re.fullmatch(r"[0-9]+", window_id):
                raise ValueError("Kitty window id is not decimal")
            _read_regular(note)
            _read_regular(note + ".pending")

            if pane_zero:
                pane0 = json.loads(_read_regular(
                    os.path.join(generation, "pane0-launch.json")
                ))
                if (
                    not isinstance(pane0, dict)
                    or pane0.get("generation") != active
                    or pane0.get("ordinal") != entry["ordinal"]
                    or pane0.get("binding") != entry
                ):
                    raise ValueError("pane-zero launch record mismatch")
            else:
                expected_path = os.path.join(
                    generation, f"pane-{entry['ordinal']}.expected-window"
                )
                expected = None
                while time.monotonic() < deadline:
                    try:
                        expected = _read_regular(expected_path).strip()
                        break
                    except FileNotFoundError:
                        time.sleep(min(0.02, max(0, deadline - time.monotonic())))
                if expected is None or not re.fullmatch(r"[0-9]+", expected):
                    raise ValueError("missing or malformed expected window")
                if expected != window_id:
                    raise ValueError("launch-returned window mismatch")

            writer = (
                "${kittyPaneRegistryWrite}"  # noqa: E501
                + "/bin/kitty-pane-registry-write"
            )
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise ValueError("bootstrap deadline expired before binding")
            subprocess.run([
                writer,
                "--window-id", window_id,
                "--kind", "codex",
                "--session-id", entry["session_id"],
                "--cwd", entry["cwd"],
            ], check=True, timeout=remaining)
            if time.monotonic() >= deadline:
                raise ValueError("bootstrap deadline expired before receipt")
            _receipt(generation, entry, "bound")
            _test_trace("bootstrap-bound")

            pause = os.environ.get("KITTY_RESTORE_TEST_PAUSE_AFTER_BOUND")
            if os.environ.get("KITTY_RESTORE_TEST") == "1" and pause:
                _write_atomic(pause, "paused\n")
                release = pause + ".release"
                while time.monotonic() < deadline and not os.path.exists(release):
                    time.sleep(0.02)
                if not os.path.exists(release):
                    raise ValueError("after-bound test seam timed out")
            if time.monotonic() >= deadline:
                raise ValueError("bootstrap deadline expired before exec")
            _test_trace("exec")
            os.execvp(resume[0], resume)
        except (
            IndexError, KeyError, OSError, TypeError, ValueError,
            subprocess.SubprocessError,
        ) as error:
            print(
                f"kitty-restore-session: Codex bootstrap failed: {error}",
                file=sys.stderr,
            )
            if receipt_target is not None:
                try:
                    _receipt(generation, receipt_target, "failed")
                except (OSError, TypeError, ValueError) as receipt_error:
                    print(
                        "kitty-restore-session: could not publish failed "
                        f"bootstrap receipt: {receipt_error}",
                        file=sys.stderr,
                    )
            _exec_safe(safe)


    def materialize_note(pane, ordinal):
        """Write this agent pane's note and one-shot marker."""
        kind = pane.get("agent_kind")
        if kind not in {"claude", "codex"}:
            return None
        directory = prepare_note_dir()
        if directory is None:
            return None
        try:
            if kind == "claude":
                cmd = unwrap_launchers(pane["cmd"])
                cwd = pane.get("cwd")
                if len(cmd) >= 3 and cmd[1] == "--resume":
                    sid = cmd[2]
                    encoded = re.sub(r"[^a-zA-Z0-9]", "-", cwd or "")
                    proj_dir = os.path.expanduser(
                        f"~/.claude/projects/{encoded}"
                    )
                    text = restore_notice(proj_dir, sid, cwd)
                else:
                    text = (
                        "This pane was restored by kitty after its prior "
                        "process tree ended. No exact Claude session was "
                        "safe to resume, so this is a fresh session. Verify "
                        "filesystem and process state before continuing."
                    )
            else:
                text = codex_restore_notice(pane.get("cwd"))
            path = os.path.join(directory, f"pane-{ordinal}.md")
            _write_atomic(path, text + "\n")
            _write_atomic(path + ".pending", "pending\n")
            return path
        except (OSError, IndexError, TypeError):
            return None


    def line_argv(cmd):
        """The leading run of `cmd` a session-file line can carry.

        Everything up to the first element holding a line break. Recovery
        notes no longer appear in argv; this still protects arbitrary
        recorded commands whose executable or arguments contain one of
        kitty's line separators. Every element kept is
        line-break-free already, so session_token() only quotes it and
        kitty's own shlex hands the exact bytes back. That exactness is
        what lets exec_pane0() match the JSON record against what kitty
        parsed, and what makes the recorded `window.cmdline` of a
        restored pane 0 a truthful record of its command rather than a
        pointer back at the launcher.
        """
        out = []
        for a in cmd:
            if LINEBREAKS.search(a):
                break
            out.append(a)
        return out


    def stub_carries_pane0(pane):
        """True when the stub's launch line starts pane 0's OWN command.

        False in exactly one case: the pane has a command whose FIRST
        element holds a line break, so line_argv() keeps nothing and
        there is no argv to put after the flag. A directory name may
        contain any byte but '/' and NUL, so a binary under such a path
        reaches here.

        emit_stub() then declines to write the launcher at all -- a
        `<self> --exec-pane0` with nothing after it is the exact
        pre-2026-09-04 shape whose recorded cmdline pointed back at the
        launcher -- and pane 0 comes up as kitty's default shell. That
        would SILENTLY drop the user's command, so main() consults the
        same predicate and restores pane 0 through kitty-pane-add like
        any other pane, where the argv travels as a list and no line
        orientation applies.

        A pure function of the snapshot, so the two processes (the
        wrapper's --emit-stub, then the restore) agree without any
        shared state: they already both call load_panes().

        A pane with NO recorded command is True, not False: nothing was
        lost, so re-adding it would only open a second empty shell.
        """
        if pane.get("agent_kind") and prepare_note_dir() is None:
            # emit_stub leaves a shell in pane 0 when it cannot provide the
            # trusted recovery note; do not re-add the agent without it.
            return True
        cmd = slice_launch(pane["cmd"])
        return not cmd or bool(line_argv(cmd))


    def _emit_safe_stub():
        """Open one plain pane when recovery state cannot be trusted."""
        if not load_panes():
            return False
        _write_atomic(stub_path(), "launch\n")
        return True


    def emit_stub(token):
        """Write kitty's --session stub: pane 0, exactly one line.

        Kitty starts directly into this single window (no default
        extra), avoiding a close-window prompt on a spurious startup
        shell. The launch line runs this script in --exec-pane0 mode
        with as much of pane 0's argv as one line can hold; the full
        canonical argv goes to pane0_path() and is what --exec-pane0
        actually execs. Recovery context is the private note referenced
        by KITTY_RESTORE_NOTE, not part of either argv representation.
        """
        panes = load_panes()
        if not panes:
            return
        generation_state = publish_generation(panes, token)
        if generation_state is None:
            return False
        p = panes[0]
        # slice_launch() here and in main(), not in load_panes(), so
        # --dump-panes still reports which session each pane resolved to.
        cmd = slice_launch(p["cmd"])
        parts = ["launch"]
        if p["cwd"]:
            parts += ["--cwd", session_token(p["cwd"])]
        if p["title"]:
            parts += ["--title", session_token(p["title"])]
        manifest = generation_state[1]
        binding = manifest["panes"].get("1")
        note = binding.get("note_path") if binding else None
        if p.get("agent_kind") and note is None:
            print(
                "kitty-restore-session: refusing to launch pane 0's "
                "agent without a trusted recovery note; opening a shell",
                file=sys.stderr,
            )
            cmd = []
            # A safe fallback, not a partial reconstruction that might still
            # carry unrepresentable data.
            parts = ["launch"]
        elif note is not None:
            parts += ["--env", session_token("KITTY_RESTORE_NOTE=" + note)]
            if p.get("agent_kind") == "codex":
                parts += [
                    "--env",
                    session_token(
                        "KITTY_RESTORE_BOOTSTRAP=" + manifest["generation"]
                    ),
                    "--env",
                    session_token("KITTY_RESTORE_ORDINAL=1"),
                    "--env",
                    session_token(
                        "KITTY_RESTORE_DEADLINE_MONOTONIC="
                        + str(manifest["deadline_monotonic"])
                    ),
                ]
        if binding and binding.get("kind") == "codex":
            carried = [
                BOOTSTRAP_FLAG,
                json.dumps(binding["resume_argv"], separators=(",", ":")),
                json.dumps(binding["safe_shell_argv"], separators=(",", ":")),
            ]
        else:
            carried = line_argv(cmd)
        if cmd and carried:
            _write_atomic(pane0_path(), json.dumps({
                "cwd": p["cwd"],
                "title": p["title"],
                "cmd": cmd,
            }))
            parts += [session_token(_self_exe()), PANE0_FLAG]
            parts += [session_token(a) for a in carried]
        elif cmd:
            # The launcher is never emitted bare: the exec-time guard would
            # turn it into a shell and the command would vanish. main() sees
            # this through stub_carries_pane0() and restores the pane over
            # remote control instead.
            print(
                "kitty-restore-session: pane 0's command starts with a "
                "line break (" + repr(cmd[0]) + "), which a session file "
                "cannot carry. Starting pane 0 as a plain shell and "
                "restoring the command as an extra pane instead.",
                file=sys.stderr,
            )
        # else: no recorded command; a bare `launch` opens kitty's default
        # shell.
        line = " ".join(parts)
        # Invariant: every token is line-break-free by construction. Refusing
        # beats a stub kitty mis-parses into extra windows; the wrapper treats
        # a missing stub as plain kitty.
        if LINEBREAKS.search(line):
            raise ValueError("stub line is not single-line: " + repr(line))
        _write_atomic(stub_path(), line + "\n")
        return True


    def _pane0_record():
        """pane0_path()'s argv, or None when it is unusable."""
        try:
            with open(pane0_path()) as fh:
                rec = json.load(fh)
        except (OSError, ValueError):
            return None
        cmd = rec.get("cmd") if isinstance(rec, dict) else None
        if (
            isinstance(cmd, list)
            and cmd
            and all(isinstance(a, str) for a in cmd)
        ):
            return cmd
        return None


    def _pane0_cmd(recorded):
        """What --exec-pane0 should become, or None for "a shell".

        `recorded` is the argv kitty parsed off the stub's launch line
        after the flag — which is also what kitty reports as this
        window's cmdline, so it is authoritative about WHICH pane this
        is. pane0_path() holds the same canonical argv and is used only
        when it EXTENDS `recorded` exactly (for an arbitrary recorded
        line break). That prefix match is what stops a pane
        launched with some other command from adopting pane 0's
        `claude --resume <sid>` and landing two panes on one session,
        which is the corruption claimed_sids exists to prevent.
        """
        if os.environ.get(PANE0_EXEC_ENV) == str(os.getpid()):
            print(
                "kitty-restore-session: this process has already been "
                "through " + PANE0_FLAG + " once, so pane 0's recorded "
                "command leads back here. Refusing to exec it again "
                "(that is a loop) and opening a shell instead.",
                file=sys.stderr,
            )
            return None
        if not recorded:
            # The stub always names pane 0's argv after the flag, so a bare
            # arrival is a pane restored from a snapshot that recorded the
            # launcher as its command.
            print(
                "kitty-restore-session: " + PANE0_FLAG + " with no "
                "command after it. Opening a shell rather than adopting "
                "whatever pane 0 was last recorded as running.",
                file=sys.stderr,
            )
            return None
        if is_pane0_launcher(recorded):
            print(
                "kitty-restore-session: refusing to exec the pane-0 "
                "launcher as pane 0's command -- that is an exec loop. "
                "Opening a shell instead.",
                file=sys.stderr,
            )
            return None
        full = _pane0_record()
        if (
            full is not None
            and not is_pane0_launcher(full)
            and full[:len(recorded)] == recorded
        ):
            return full
        return recorded


    def exec_pane0(recorded):
        """Become pane 0's real command, inside the window kitty made.

        Reached only from the stub's launch line. pane0_path() contains
        the same canonical command, possibly extending the line-safe
        prefix recorded in the stub. It never contains recovery context.
        """
        if recorded and recorded[0] == BOOTSTRAP_FLAG:
            os.environ[PANE0_EXEC_ENV] = str(os.getpid())
            if len(recorded) == 3:
                bootstrap(recorded[1], recorded[2], pane_zero=True)
            _exec_safe(_argv_json(recorded[2]) if len(recorded) > 2 else None)
        cmd = _pane0_cmd(recorded)
        if cmd is None:
            # Hand the user a shell rather than let kitty close an
            # empty pane out from under them.
            cmd = [os.environ.get("SHELL") or "/bin/sh"]
        # Survives the exec, so a second arrival in this process is refused
        # above, whatever route brought it back. The argv checks catch known
        # shapes; this catches the rest.
        os.environ[PANE0_EXEC_ENV] = str(os.getpid())
        try:
            os.execvp(cmd[0], cmd)
        except OSError:
            os.execvp("/bin/sh", ["/bin/sh"])


    def _stage_failure(generation, ordinal, stage, detail=""):
        message = (
            "kitty-restore-session: "
            f"generation={generation} ordinal={ordinal} stage={stage}"
        )
        if detail:
            message += " " + detail
        print(message, file=sys.stderr)


    def _kitty_ls(sock, deadline):
        remaining = _remaining(deadline)
        if remaining <= 0:
            return None
        try:
            result = subprocess.run(
                ["kitty", "@", "--to", sock, "ls"],
                check=False,
                capture_output=True,
                text=True,
                timeout=remaining,
            )
            if result.returncode != 0:
                return None
            data = json.loads(result.stdout)
            return data if isinstance(data, list) else None
        except (OSError, ValueError, subprocess.TimeoutExpired):
            return None


    def _all_windows(state):
        if not isinstance(state, list):
            return []
        return [
            window
            for os_window in state
            if isinstance(os_window, dict)
            for tab in os_window.get("tabs", [])
            if isinstance(tab, dict)
            for window in tab.get("windows", [])
            if isinstance(window, dict)
        ]


    def _foreground_has(window, argv):
        return any(
            isinstance(process, dict) and process.get("cmdline") == argv
            for process in window.get("foreground_processes", [])
        )


    def _registry_window(entry):
        path = os.path.join(cache_dir(), "pane-sessions.tsv")
        try:
            rows = _read_regular(path).splitlines()
        except OSError:
            return None
        matches = []
        for row in rows:
            fields = row.split("\t")
            if (
                len(fields) >= 5
                and fields[0].isdigit()
                and fields[1] == "codex"
                and fields[2] == entry["session_id"]
                and fields[3] == entry["cwd"]
            ):
                matches.append(int(fields[0]))
        return matches[0] if len(matches) == 1 else None


    def _regular_marker(path):
        try:
            return stat.S_ISREG(os.lstat(path).st_mode)
        except OSError:
            return False


    def _deliver_codex_draft(sock, entry, window_id, deadline, generation):
        note = entry["note_path"]
        pending = note + ".pending"
        sending = note + ".sending"
        uncertain = note + ".uncertain"
        if _regular_marker(uncertain):
            return True
        if not _regular_marker(pending):
            return False
        state = _kitty_ls(sock, deadline)
        targets = [
            window
            for window in _all_windows(state)
            if window.get("id") == window_id
            and _foreground_has(window, entry["resume_argv"])
        ]
        if len(targets) != 1:
            _stage_failure(
                generation, entry["ordinal"], "preflight",
                "exact settled target unavailable",
            )
            return False
        try:
            os.replace(pending, sending)
            os.chmod(sending, 0o600)
            _fsync_directory(os.path.dirname(note), "draft-claim")
        except OSError as error:
            print(
                "kitty-restore-session: draft claim is not durable: "
                f"{error}",
                file=sys.stderr,
            )
            return False
        if (
            os.environ.get("KITTY_RESTORE_TEST") == "1"
            and os.environ.get("KITTY_RESTORE_TEST_FAIL_BEFORE_SEND") == "1"
        ):
            try:
                os.replace(sending, pending)
                os.chmod(pending, 0o600)
                _fsync_directory(os.path.dirname(note), "draft-rollback")
            except OSError as error:
                print(
                    "kitty-restore-session: could not roll back draft "
                    f"claim before send: {error}",
                    file=sys.stderr,
                )
            return False

        remaining = _remaining(deadline)
        if remaining <= 0:
            try:
                os.replace(sending, pending)
                os.chmod(pending, 0o600)
                _fsync_directory(os.path.dirname(note), "draft-rollback")
            except OSError as error:
                print(
                    "kitty-restore-session: could not roll back expired "
                    f"draft claim: {error}",
                    file=sys.stderr,
                )
            return False
        try:
            subprocess.run(
                [
                    "kitty", "@", "--to", sock, "send-text",
                    "--match", f"id:{window_id}", "--stdin",
                ],
                input="Read $KITTY_RESTORE_NOTE.",
                text=True,
                check=False,
                capture_output=True,
                timeout=remaining,
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            print(
                "kitty-restore-session: draft send invocation failed: "
                f"{error}",
                file=sys.stderr,
            )
        if (
            os.environ.get("KITTY_RESTORE_TEST") == "1"
            and os.environ.get(
                "KITTY_RESTORE_TEST_LEAVE_SENDING_AFTER_SEND"
            ) == "1"
        ):
            return True
        try:
            if os.path.lexists(uncertain):
                os.unlink(sending)
            else:
                os.replace(sending, uncertain)
                os.chmod(uncertain, 0o600)
            _fsync_directory(os.path.dirname(note), "draft-uncertain")
        except OSError as error:
            print(
                "kitty-restore-session: draft uncertainty is not durable: "
                f"{error}",
                file=sys.stderr,
            )
            return False
        return _regular_marker(uncertain)


    def _finish_restore_guard(root, generation):
        guard = os.path.join(root, "restore-incomplete")
        clearing = os.path.join(root, "restore-clearing")
        complete = os.path.join(root, "restore-complete")
        try:
            original = _read_regular(guard)
            payload = json.loads(original)
            if payload.get("generation") != generation:
                raise OSError("restore guard generation changed")
            # Remove a stale completion receipt while the primary guard is
            # still durable, then publish the clearing marker before unlinking
            # that primary. If both the unlink fsync and primary recreation
            # fail, this pre-durable marker remains the saver-visible barrier.
            if os.path.lexists(complete):
                _remove_state_entry(complete)
            _write_atomic(clearing, generation + "\n")
            os.unlink(guard)
            try:
                _fsync_directory(root, "guard-clear")
            except OSError as clear_error:
                # An unlink followed by a failed directory fsync has an
                # unknowable crash outcome. Restore the visible guard before
                # reporting failure; _write_atomic replaces the name before
                # its own directory fsync, so even that fsync failing leaves
                # an incomplete marker rather than a false success claim.
                restore_error = None
                try:
                    if (
                        os.environ.get("KITTY_RESTORE_TEST") == "1"
                        and os.environ.get(
                            "KITTY_RESTORE_TEST_FAIL_GUARD_RESTORE"
                        ) == "1"
                    ):
                        raise OSError(
                            "injected primary guard restoration failure"
                        )
                    _write_atomic(guard, original)
                except OSError as error:
                    restore_error = error
                detail = str(clear_error)
                if restore_error is not None:
                    detail += f"; guard restoration: {restore_error}"
                _stage_failure(generation, 0, "guard-removal", detail)
                return False
            # Clearing stays the barrier until the completion receipt is
            # durable: a post-replace fsync error may leave a visible receipt,
            # which the saver refuses while clearing exists. Receipt cleanup is
            # hygiene only.
            try:
                _write_atomic(complete, generation + "\n")
            except OSError as publish_error:
                cleanup_error = None
                try:
                    if (
                        os.environ.get("KITTY_RESTORE_TEST") == "1"
                        and os.environ.get(
                            "KITTY_RESTORE_TEST_FAIL_COMPLETION_CLEANUP"
                        ) == "1"
                    ):
                        raise OSError(
                            "injected completion receipt cleanup failure"
                        )
                    if os.path.lexists(complete):
                        _remove_state_entry(complete)
                except OSError as error:
                    cleanup_error = error
                detail = str(publish_error)
                if cleanup_error is not None:
                    detail += f"; completion cleanup: {cleanup_error}"
                raise OSError(detail)

            # A durable completion receipt makes this unlink safe: if its
            # directory fsync fails, the live name is gone and saving is safe;
            # after a crash the conservative outcome is that clearing returns
            # and blocks until the next begin reconciles the fixed markers.
            os.unlink(clearing)
            try:
                _fsync_directory(root, "completion-clear")
            except OSError as cleanup_error:
                print(
                    "kitty-restore-session: completion cleanup is not "
                    f"durable: {cleanup_error}",
                    file=sys.stderr,
                )
            return True
        except (OSError, TypeError, ValueError) as error:
            _stage_failure(generation, 0, "guard-removal", str(error))
            return False


    def restore_topology():
        panes = load_panes()
        if not panes:
            return False
        try:
            active, generation_dir, manifest = load_active_generation()
            deadline = float(manifest["deadline_monotonic"])
        except (OSError, KeyError, TypeError, ValueError) as error:
            _stage_failure("unknown", 0, "generation", str(error))
            return False
        root = os.path.dirname(generation_dir)
        try:
            _require_restore_guard(root, active)
            _write_restore_guard(root, active, "launching")
        except OSError as error:
            _stage_failure(active, 0, "guard", str(error))
            return False

        first = 1 if stub_carries_pane0(panes[0]) else 0
        sock = find_socket(deadline=deadline)
        if not sock:
            _stage_failure(active, 0, "socket", "socket never appeared")
            return False

        codex = {}
        all_success = True
        pane_one = manifest.get("panes", {}).get("1")
        if first == 1 and isinstance(pane_one, dict) \
                and pane_one.get("kind") == "codex":
            codex[1] = {"entry": pane_one, "window_id": None,
                        "launch_return": True, "window_seen": False}

        for ordinal, pane in enumerate(panes[first:], start=first + 1):
            binding = None
            argv = ["kitty-pane-add"]
            if pane["cwd"]:
                argv += ["--cwd", pane["cwd"]]
            if pane["title"]:
                argv += ["--title", pane["title"]]
            cmd = pane["cmd"]
            if pane.get("agent_kind"):
                binding = manifest.get("panes", {}).get(str(ordinal))
                if not isinstance(binding, dict):
                    binding = None
                note = binding.get("note_path") if binding else None
                if note is None or binding.get("kind") != pane.get("agent_kind"):
                    cmd = pane["shell_cmd"]
                    all_success = False
                else:
                    argv += ["--env", "KITTY_RESTORE_NOTE=" + note]
                    if binding["kind"] == "codex":
                        carried_resume = unwrap_launchers(pane.get("cmd") or [])
                        carried_safe = pane.get("shell_cmd") or ["/bin/sh"]
                        argv += [
                            "--env", "KITTY_RESTORE_BOOTSTRAP=" + active,
                            "--env", "KITTY_RESTORE_ORDINAL=" + str(ordinal),
                            "--env", "KITTY_RESTORE_DEADLINE_MONOTONIC="
                            + str(deadline),
                        ]
                        cmd = [
                            _self_exe(), BOOTSTRAP_FLAG,
                            json.dumps(carried_resume, separators=(",", ":")),
                            json.dumps(carried_safe, separators=(",", ":")),
                        ]
            if cmd:
                argv += ["--", *slice_launch(cmd)]
            remaining = _remaining(deadline)
            if remaining <= 0:
                _stage_failure(active, ordinal, "launch-return", "deadline")
                all_success = False
                continue
            try:
                result = subprocess.run(
                    argv, check=False, capture_output=True, text=True,
                    timeout=remaining,
                )
            except (OSError, subprocess.TimeoutExpired) as error:
                _stage_failure(active, ordinal, "launch-return", str(error))
                all_success = False
                if binding and binding.get("kind") == "codex":
                    codex[ordinal] = {
                        "entry": binding, "window_id": None,
                        "launch_return": False, "window_seen": False,
                    }
                continue
            if result.stderr:
                sys.stderr.write(result.stderr)
            if result.returncode != 0:
                _stage_failure(
                    active, ordinal, "launch-return",
                    f"exit={result.returncode}",
                )
                all_success = False
            if binding and binding.get("kind") == "codex":
                returned = result.stdout.strip()
                valid_return = (
                    result.returncode == 0
                    and re.fullmatch(r"[0-9]+", returned) is not None
                )
                window_id = int(returned) if valid_return else None
                codex[ordinal] = {
                    "entry": binding,
                    "window_id": window_id,
                    "launch_return": valid_return,
                    "window_seen": False,
                }
                if not valid_return:
                    _stage_failure(active, ordinal, "launch-return")
                    all_success = False
                else:
                    try:
                        _write_atomic(
                            os.path.join(
                                generation_dir,
                                f"pane-{ordinal}.expected-window",
                            ),
                            returned + "\n",
                        )
                    except OSError as error:
                        _stage_failure(
                            active, ordinal, "expected-window", str(error)
                        )
                        all_success = False

        if (
            os.environ.get("KITTY_RESTORE_TEST") == "1"
            and os.environ.get("KITTY_RESTORE_TEST_LAUNCH_ONLY") == "1"
        ):
            return True

        unsettled = set(codex)
        successful = {}
        while unsettled and _remaining(deadline) > 0:
            state = _kitty_ls(sock, deadline)
            windows = _all_windows(state)
            for ordinal in list(unsettled):
                record = codex[ordinal]
                entry = record["entry"]
                window_id = record["window_id"]
                registry_id = _registry_window(entry)
                if window_id is None:
                    window_id = registry_id
                    record["window_id"] = window_id
                window = next(
                    (item for item in windows if item.get("id") == window_id),
                    None,
                )
                if window is not None:
                    record["window_seen"] = True
                bound = _regular_marker(os.path.join(
                    generation_dir, f"pane-{ordinal}.bootstrap-bound"
                ))
                failed = _regular_marker(os.path.join(
                    generation_dir, f"pane-{ordinal}.bootstrap-failed"
                ))
                if (
                    window is not None
                    and bound
                    and registry_id == window_id
                    and _foreground_has(window, entry["resume_argv"])
                ):
                    successful[ordinal] = window_id
                    unsettled.remove(ordinal)
                elif (
                    window is not None
                    and failed
                    and _foreground_has(window, entry["safe_shell_argv"])
                ):
                    all_success = False
                    unsettled.remove(ordinal)
            if unsettled:
                time.sleep(min(0.02, _remaining(deadline)))

        for ordinal in unsettled:
            record = codex[ordinal]
            entry = record["entry"]
            if not record["launch_return"]:
                stage = "launch-return"
            elif not _regular_marker(os.path.join(
                generation_dir, f"pane-{ordinal}.bootstrap-bound"
            )) and not _regular_marker(os.path.join(
                generation_dir, f"pane-{ordinal}.bootstrap-failed"
            )):
                stage = "bootstrap-receipt"
            else:
                stage = (
                    "foreground-settlement"
                    if record["window_seen"]
                    else "expected-window"
                )
            _stage_failure(active, ordinal, stage, "deadline expired")
            all_success = False

        for ordinal, window_id in successful.items():
            if not _deliver_codex_draft(
                sock, codex[ordinal]["entry"], window_id, deadline, active
            ):
                all_success = False

        if all_success and not unsettled:
            if not _finish_restore_guard(root, active):
                all_success = False
        return all_success and not unsettled


    def main():
        # Dispatch on argv[1] positionally: everything after --exec-pane0 is
        # pane 0's own argv, which may mention --emit-stub.
        mode = sys.argv[1] if len(sys.argv) > 1 else None

        if mode == "--begin-restore":
            try:
                with restore_transaction_lock():
                    _, token = _begin_restore_guard()
                print(token)
                return 0
            except OSError as error:
                print(
                    "kitty-restore-session: could not write planned restore "
                    f"guard: {error}",
                    file=sys.stderr,
                )
                return 1

        if mode == "--cancel-restore":
            token = sys.argv[2] if len(sys.argv) > 2 else ""
            try:
                root = prepare_note_dir()
                if root is None:
                    raise OSError("unsafe recovery root")
                with restore_transaction_lock():
                    return 0 if _finish_restore_guard(root, token) else 1
            except OSError as error:
                _stage_failure(token or "unknown", 0, "guard-removal", str(error))
                return 1

        if mode == "--emit-stub":
            with restore_transaction_lock():
                # A state root that is unrepresentable or symlinked cannot
                # carry a private generation: fall back to the safe shell
                # without launching an agent.
                root = prepare_note_dir()
                if root is None:
                    return 0 if _emit_safe_stub() else 1
                token = os.environ.get("KITTY_RESTORE_GENERATION")
                try:
                    if token:
                        _require_restore_guard(root, token)
                    else:
                        _, token = _begin_restore_guard()
                except OSError as error:
                    _stage_failure(token or "unknown", 0, "guard", str(error))
                    return 1
                return 0 if emit_stub(token) else 1

        if mode == PANE0_FLAG:
            exec_pane0(sys.argv[2:])
            return

        if mode == BOOTSTRAP_FLAG:
            resume_json = sys.argv[2] if len(sys.argv) > 2 else None
            safe_json = sys.argv[3] if len(sys.argv) > 3 else None
            bootstrap(resume_json, safe_json)
            return 0

        if mode == "--dump-panes":
            # Test-only: resolved panes as JSON, so tests can inspect each
            # pane's resume outcome without a kitty.
            json.dump(load_panes(), sys.stdout)
            return 0

        with restore_transaction_lock():
            return 0 if restore_topology() else 1


    if __name__ == "__main__":
        raise SystemExit(main())
  '';

  # Claude Code and Codex SessionStart hook: record (kitty_window_id,
  # agent_kind, session_id, cwd) in pane-sessions.tsv, which
  # kitty-session-enrich joins onto snapshots so restore resumes each pane's
  # exact session. claude does not keep its session jsonl open, so
  # /proc/<pid>/fd cannot tell. Reads hook JSON on stdin; a silent no-op
  # without KITTY_WINDOW_ID, so it is safe to wire globally.
  claudeKittyPaneRecord = pkgs.writeShellApplication {
    name = "claude-kitty-pane-record";
    runtimeInputs = with pkgs; [
      jq coreutils util-linux gawk kitty python3 kittyPaneRegistryWrite
    ];
    text = import ../lib/script.nix ./claude-kitty-pane-record.sh {
      codexOptionsWithValue = lib.concatStringsSep "|" codexOptionsWithValue;
      codexVariadicOptions = lib.concatStringsSep "|" codexVariadicOptions;
      codexVariadicInlinePatterns = lib.concatStringsSep "|" codexVariadicInlinePatterns;
      codexNoninteractiveSubcommands = lib.concatStringsSep "|" (codexNoninteractiveSubcommands ++ codexNoninteractiveFlags);
    };
  };

  # Enrich `kitty @ ls` JSON with per-pane Claude session or Codex thread ids
  # from the registry, keyed by kitty window id; legacy untyped rows count only
  # when the live foreground agent disambiguates them. Rows for windows no
  # longer live are pruned on every run. Exit 2 = collision risk (a same-kind,
  # same-cwd pane lacks an exact row, or an id is duplicated): the save wrapper
  # keeps the prior snapshot.
  kittySessionEnrich = pkgs.writers.writePython3Bin "kitty-session-enrich" {} ''
    import fcntl
    import json
    import os
    import re
    import sys
    import tempfile

    # Test-only seam: KITTY_ENRICH_TSV is honored only when
    # KITTY_ENRICH_TEST=1 is also set, so a stray export in a user's
    # shell rc can't silently re-route lookups in production.
    DEFAULT_TSV = os.path.join(
        os.environ.get(
            "XDG_CACHE_HOME",
            os.path.join(os.path.expanduser("~"), ".cache"),
        ),
        "kitty-session",
        "pane-sessions.tsv",
    )
    if os.environ.get("KITTY_ENRICH_TEST") == "1":
        TSV_PATH = os.environ.get("KITTY_ENRICH_TSV", DEFAULT_TSV)
    else:
        TSV_PATH = DEFAULT_TSV

    UUID_RE = re.compile(
        r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-"
        r"[0-9a-f]{4}-[0-9a-f]{12}$"
    )

    UNSAFE_TSV_RE = re.compile(
        r"[\t\n\v\f\r\x1c-\x1e\x85\u2028\u2029]"
    )


    ${kittyPane0LaunchPy}

    ${claudeSliceLaunchPy}

    def load_tsv():
        """Return {window_id: (kind-or-None, session_id)}.

        Four fields are the legacy Claude-only schema; five fields require
        an explicit known kind. Reject unknown and extra fields rather than
        partially reinterpreting them.
        """
        if not os.path.isfile(TSV_PATH):
            return {}
        out = {}
        try:
            with open(TSV_PATH) as fh:
                for line in fh:
                    parts = line.rstrip("\n").split("\t")
                    if len(parts) == 4:
                        wid, sid = parts[0], parts[1]
                        kind = None
                        cwd, timestamp = parts[2], parts[3]
                    elif len(parts) == 5 and parts[1] in {"claude", "codex"}:
                        wid, kind, sid = parts[0], parts[1], parts[2]
                        cwd, timestamp = parts[3], parts[4]
                    else:
                        continue
                    if (
                        not wid.isdigit()
                        or not UUID_RE.match(sid)
                        or not cwd
                        or UNSAFE_TSV_RE.search(cwd)
                        or not timestamp.isdigit()
                    ):
                        continue
                    out[int(wid)] = (kind, sid)
        except OSError:
            return {}
        return out


    def prune_tsv(live_window_ids):
        """Drop TSV entries for windows no longer in `kitty @ ls`.

        Holds the same flock the SessionStart hook
        (claude-kitty-pane-record) takes, so a concurrent row append
        can't slip in between our read and our atomic replace and get
        silently dropped. Window without the lock was ~ms but real.
        """
        if not os.path.isfile(TSV_PATH):
            return
        d = os.path.dirname(TSV_PATH)
        lock_path = os.path.join(d, ".pane-sessions.lock")
        try:
            lock_fh = open(lock_path, "w")
        except OSError:
            return
        try:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX)
            try:
                with open(TSV_PATH) as fh:
                    lines = fh.readlines()
            except OSError:
                return
            kept = []
            for line in lines:
                parts = line.rstrip("\n").split("\t")
                if len(parts) < 2:
                    continue
                wid = parts[0]
                if wid.isdigit() and int(wid) in live_window_ids:
                    kept.append(line)
            if len(kept) == len(lines):
                return
            try:
                fd, tmp = tempfile.mkstemp(
                    dir=d, prefix=".pane-sessions.tsv."
                )
            except OSError:
                return
            try:
                with os.fdopen(fd, "w") as fh:
                    fh.writelines(kept)
                os.replace(tmp, TSV_PATH)
            except OSError:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
        finally:
            lock_fh.close()


    def enrich(data):
        """Annotate each interactive agent pane with its exact id. Returns
        (data, collision_risk) where collision_risk is True when the
        snapshot is partial in a way that would collapse same-cwd
        sibling panes on restore: a same-kind/same-cwd group is partial,
        or one exact identity appears in multiple panes. The caller uses
        this to preserve the prior good snapshot rather than commit risk.
        """
        # No internal-window filter needed: `live` only selects TSV rows to
        # prune, an overlay never ran SessionStart, and the collision check
        # keys off has_claude.
        tsv = load_tsv()
        live = set()
        agent_panes_by_cwd = {}
        identities = {}
        for osw in data:
            for tab in osw.get("tabs", []):
                for win in tab.get("windows", []):
                    wid = win.get("id")
                    if isinstance(wid, int):
                        live.add(wid)
                    # Typed row selects its matching live root when Kitty's
                    # stable argv is a shell. Stable interactive argv wins
                    # outright and preserves Claude zombie recovery. Without
                    # either signal, mixed kinds fail safe instead of using
                    # foreground PID order.
                    entry = tsv.get(wid) if isinstance(wid, int) else None
                    expected_kind = entry[0] if entry is not None else None
                    kind, _cmdline = select_pane_agent(win, expected_kind)
                    if kind is None:
                        continue
                    sid = None
                    if entry is not None:
                        row_kind, row_sid = entry
                        if row_kind is None or row_kind == kind:
                            sid = row_sid
                    if sid:
                        win[kind + "_session_id"] = sid
                        identities[(kind, sid)] = (
                            identities.get((kind, sid), 0) + 1
                        )
                    cwd = win.get("cwd") or ""
                    agent_panes_by_cwd.setdefault((kind, cwd), []).append(sid)
        prune_tsv(live)
        collision_risk = any(
            len(sids) > 1 and any(s is None for s in sids)
            for sids in agent_panes_by_cwd.values()
        ) or any(count > 1 for count in identities.values())
        return data, collision_risk


    def main():
        try:
            data = json.load(sys.stdin)
        except json.JSONDecodeError:
            sys.exit(0)
        enriched, collision_risk = enrich(data)
        json.dump(enriched, sys.stdout)
        # Exit 2 (distinct from 1 = generic error) signals "snapshot
        # would collide on restore; caller should preserve prior good".
        if collision_risk:
            sys.exit(2)


    if __name__ == "__main__":
        main()
  '';

  # ctrl+v: only the application can paste an image, and kitty's paste reads
  # text/plain only, so always claiming the chord would make an image-only
  # clipboard paste nothing. The channel back to kitty is the fd socket pair
  # `launch --allow-remote-control` creates (KITTY_LISTEN_ON=fd:N), not a
  # /tmp/kitty.sock-* glob: it reaches only the launching instance, and
  # `send-key` without --match goes to the window the key was pressed in.
  kittyPasteSmart = pkgs.writeShellApplication {
    name = "kitty-paste-smart";
    # gnugrep must be listed: an unlisted grep comes from kitty's PATH, and a
    # missing one makes the `if` false (rc 127 is not fatal there), so an image
    # would paste as text.
    runtimeInputs = [ pkgs.xclip pkgs.coreutils pkgs.gnugrep ];
    text = import ../lib/script.nix ./kitty-paste-smart.sh {
      kitty = pkgs.kitty;
    };
  };

  # ctrl+shift+c copy filter: rejoin lines a TUI hard-wrapped with a hanging
  # indent. A block is one non-indented line followed by lines all starting
  # with the same K>0 spaces; those are stripped and the block joined with
  # single spaces. A uniformly indented multi-line shell body collapses too;
  # the escape hatch is ctrl+shift+alt+c (plain copy_to_clipboard).
  kittyCopyUnwrap = pkgs.writers.writePython3Bin "kitty-copy-unwrap" {} ''
    import sys


    def unwrap(text):
        lines = text.split("\n")
        out = []
        i = 0
        while i < len(lines):
            cur = lines[i]
            if cur and cur[0] != " " and i + 1 < len(lines):
                nxt = lines[i + 1]
                stripped = nxt.lstrip(" ")
                k = len(nxt) - len(stripped)
                if k > 0 and stripped:
                    block = [cur.rstrip()]
                    j = i + 1
                    while (
                        j < len(lines)
                        and len(lines[j]) > k
                        and lines[j][:k] == " " * k
                        and lines[j][k] != " "
                    ):
                        block.append(lines[j][k:].rstrip())
                        j += 1
                    out.append(" ".join(block))
                    i = j
                    continue
            out.append(cur)
            i += 1
        return "\n".join(out)


    sys.stdout.write(unwrap(sys.stdin.read()))
  '';

  # saveIntervalSeconds: kitty-session-save.timer's period, shared with the
  # collapse guard.
  saveIntervalSeconds = 60;
  # failedRelaunchBurst: relaunches one bad-restore episode produces before a
  # human steps in; each can re-save a degraded topology.
  failedRelaunchBurst = 3;
  # A pane-count collapse is believed only after surviving a whole burst: each
  # failed relaunch persists at most one degraded snapshot, one tick apart.
  collapseGraceSeconds = failedRelaunchBurst * saveIntervalSeconds;
  # collapseDivisor: a sharp drop loses at least this fraction of the panes
  # between two ticks; closing panes one at a time never trips it.
  collapseDivisor = 2;
  # historyBurstsCovered: bad episodes the history must outlive. The ring keeps
  # one entry per distinct pane count, so an episode fills at most
  # failedRelaunchBurst slots.
  historyBurstsCovered = 4;
  snapshotHistoryKeep = failedRelaunchBurst * historyBurstsCovered;
  # historyMinPanes: smaller snapshots are not worth restoring, so they never
  # enter the ring and cannot evict one that is.
  historyMinPanes = 2;

  # Decide whether an enriched snapshot may replace the current one, and keep a
  # bounded history. Separate from kitty-session-save so a test can run it
  # without a kitty. Exit 0 = committed, 3 = refused (prior snapshot kept), 1 =
  # bad usage or unreadable candidate.
  kittySessionCommit = pkgs.writers.writePython3Bin "kitty-session-commit" {} ''
    """Commit a kitty snapshot, or preserve the prior good one.

    Usage: kitty-session-commit <cache-dir>   (candidate JSON on stdin)
    """
    import json
    import os
    import re
    import shutil
    import sys
    import time


    ${kittyInternalWindowPy}

    # Injected from home/kitty.nix, so tests read the deployed values.
    SAVE_INTERVAL_S = ${toString saveIntervalSeconds}
    FAILED_RELAUNCH_BURST = ${toString failedRelaunchBurst}
    COLLAPSE_GRACE_S = ${toString collapseGraceSeconds}
    COLLAPSE_DIVISOR = ${toString collapseDivisor}
    HISTORY_KEEP = ${toString snapshotHistoryKeep}
    HISTORY_MIN_PANES = ${toString historyMinPanes}

    HISTORY_RE = re.compile(r"^snapshot-\d+\.\d+-(\d+)p\.json$")


    def real_pane_count(data):
        """Panes a human would recognise as theirs.

        Excludes kitty's own overlay windows for the same reason
        kitty-pane-add does: an error overlay padding the count is
        exactly what would disarm the collapse guard below.
        """
        n = 0
        for osw in data:
            for tab in osw.get("tabs", []):
                for win in tab.get("windows", []):
                    if not window_is_internal(win):
                        n += 1
        return n


    def _load(path):
        """The current snapshot, or None when there isn't a usable one.

        A truncated or hand-mangled snapshot.json reads as "no prior
        good": committing over it is right, and it must not take the
        save timer down with a traceback every 60 seconds.
        """
        try:
            with open(path) as fh:
                data = json.load(fh)
        except (OSError, ValueError):
            return None
        return data if isinstance(data, list) else None


    # These files hold cwds, window titles, argv and claude session ids: no
    # secrets, but private.
    STATE_FILE_MODE = 0o600
    STATE_DIR_MODE = 0o700


    def _secure_dir(path):
        """Create `path` private, and keep it that way."""
        try:
            os.makedirs(path, mode=STATE_DIR_MODE, exist_ok=True)
            os.chmod(path, STATE_DIR_MODE)
        except OSError:
            return False
        return True


    def _history_names(hdir):
        try:
            names = os.listdir(hdir)
        except OSError:
            return []
        return sorted(n for n in names if HISTORY_RE.match(n))


    def _entry_for_panes(hdir, count, skip=None):
        """The history entry currently holding a `count`-pane topology.

        At most one exists: rotate() below keeps the ring as one SLOT
        per distinct pane count, so the count is the slot key.
        """
        suffix = "-%dp.json" % count
        for name in _history_names(hdir):
            if name != skip and name.endswith(suffix):
                return name
        return None


    def collapsed(prev_count, new_count, snap_path):
        """True when the pane count fell off a cliff, recently.

        Two conditions, both needed. The DROP has to be sharp
        (COLLAPSE_DIVISOR), which a user closing panes one at a time
        never produces between two ticks. And the prior snapshot has to
        be YOUNGER than the grace window, because a crash-and-relaunch
        burst resolves inside it while a deliberate close does not — so
        a real shrink is accepted a few minutes late instead of never.
        Not writing is what keeps the age growing: preserving leaves
        snapshot.json's mtime alone, so the window cannot renew itself.
        """
        # Below the smallest recoverable topology there is nothing to
        # protect, so the same input that keeps such a snapshot out of
        # the history also switches the guard off.
        if prev_count < HISTORY_MIN_PANES:
            return False
        if new_count * COLLAPSE_DIVISOR > prev_count:
            return False
        try:
            age = time.time() - os.path.getmtime(snap_path)
        except OSError:
            return False
        return age < COLLAPSE_GRACE_S


    def rotate(dirpath, snap_path, prev_count):
        """Keep the outgoing snapshot as its topology size's entry.

        The ring is one SLOT PER DISTINCT PANE COUNT, each holding the
        FRESHEST snapshot seen at that size. Three properties follow,
        and all three are load bearing:

        * Bounded churn. A session sitting at one size (or oscillating
          between two) replaces its own slot every tick instead of
          appending, so it cannot flush the recoverable topologies out
          by waiting — which a 60s timer would otherwise do in
          HISTORY_KEEP minutes.
        * Nothing recoverable is discarded on the way out. Keying on
          "has the count CHANGED since the last rotation" instead was
          the 2026-09-04 loss in miniature: a 6-pane entry rotated in
          days ago made today's 6-pane snapshot look like a duplicate,
          so when the post-crash collapse finally outlived the grace
          window it overwrote the only copy carrying live session ids
          and left the stale one behind. Same count is not same state.
        * A snapshot below HISTORY_MIN_PANES never enters the ring at
          all, so a degenerate state cannot evict a good one.

        Write-then-unlink, never the reverse: a failed copy must not be
        able to leave a size with no entry at all.
        """
        if prev_count < HISTORY_MIN_PANES:
            return
        hdir = os.path.join(dirpath, "history")
        if not _secure_dir(hdir):
            return
        name = "snapshot-%.6f-%dp.json" % (time.time(), prev_count)
        try:
            dest = os.path.join(hdir, name)
            shutil.copyfile(snap_path, dest)
            os.chmod(dest, STATE_FILE_MODE)
        except OSError:
            return
        stale = _entry_for_panes(hdir, prev_count, skip=name)
        if stale is not None:
            try:
                os.unlink(os.path.join(hdir, stale))
            except OSError:
                pass
        sys.stderr.write(
            "kitty-session-commit: rotated %d-pane snapshot to %s\n"
            % (prev_count, name)
        )
        prune(hdir)


    def prune(hdir):
        names = _history_names(hdir)
        for name in names[:max(len(names) - HISTORY_KEEP, 0)]:
            try:
                os.unlink(os.path.join(hdir, name))
            except OSError:
                pass


    def _write_atomic(path, text):
        """Replace `path` with `text`, private and without following a
        symlink planted at the temp name. Same rule as
        kitty-restore-session's writer -- see STATE_FILE_MODE above."""
        tmp = path + ".tmp"
        fd = os.open(
            tmp,
            os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW,
            STATE_FILE_MODE,
        )
        os.fchmod(fd, STATE_FILE_MODE)
        with os.fdopen(fd, "w") as fh:
            fh.write(text)
        os.replace(tmp, path)


    def main():
        if len(sys.argv) < 2:
            sys.stderr.write("usage: kitty-session-commit <cache-dir>\n")
            sys.exit(1)
        dirpath = sys.argv[1]
        try:
            cand = json.load(sys.stdin)
        except ValueError:
            sys.stderr.write("kitty-session-commit: candidate is not JSON\n")
            sys.exit(1)
        if not isinstance(cand, list):
            sys.stderr.write("kitty-session-commit: candidate is not a list\n")
            sys.exit(1)

        snap_path = os.path.join(dirpath, "snapshot.json")
        prev = _load(snap_path)
        new_count = real_pane_count(cand)
        prev_count = real_pane_count(prev) if prev is not None else 0

        if prev is not None and collapsed(prev_count, new_count, snap_path):
            sys.stderr.write(
                "kitty-session-commit: refusing %d-pane snapshot over a "
                "%d-pane one saved %ds ago; preserving prior good\n"
                % (
                    new_count, prev_count,
                    int(time.time() - os.path.getmtime(snap_path)),
                )
            )
            sys.exit(3)

        if prev is not None:
            rotate(dirpath, snap_path, prev_count)
        _write_atomic(snap_path, json.dumps(cand))


    if __name__ == "__main__":
        main()
  '';

  # Snapshot current kitty state. No-op if no kitty is listening.
  kittySessionSave = pkgs.writeShellApplication {
    name = "kitty-session-save";
    runtimeInputs = [
      pkgs.kitty
      kittySessionConvert
      kittySessionEnrich
      kittySessionCommit
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = builtins.readFile ./kitty-session-save.sh;
  };

  # Drop-in replacement for `kitty`: symlinkJoin keeps the upstream package
  # (man pages, terminfo, .desktop, icons) and replaces bin/kitty with the
  # session-restoring wrapper, which calls the real kitty by store path.
  # --session is injected only on first launch; later launches reuse the
  # instance via `-1`.
  kittyWithSession = pkgs.symlinkJoin {
    name = "kitty-with-session";
    paths = [ pkgs.kitty ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      rm $out/bin/kitty
      cat > $out/bin/kitty <<EOF
      #!${pkgs.bash}/bin/bash
      set -euo pipefail
      # Remote-control calls (kitty @ subcmd) pass through untouched: -1 or
      # --session would break the argv kitty's @ parser expects.
      if [ "\''${1:-}" = "@" ]; then
        exec ${pkgs.kitty}/bin/kitty "\$@"
      fi
      session_dir="\''${XDG_CACHE_HOME:-\$HOME/.cache}/kitty-session"
      ${pkgs.coreutils}/bin/install -d -m 700 "\$session_dir"
      snap="\$session_dir/snapshot.json"

      # Serialize the whole cold-start decision (socket probe, stale cleanup,
      # TSV reset, stub, restore). A second wrapper first waits for the
      # winner's socket to join it; if that is slow, it blocks on the lock and
      # decides afresh.
      exec 8>"\$session_dir/restore.lock"
      if ! ${pkgs.util-linux}/bin/flock -n 8; then
        for _attempt in \$(${pkgs.coreutils}/bin/seq 1 50); do
          for f in /tmp/kitty.sock-*; do
            [ -S "\$f" ] || continue
            if ${pkgs.kitty}/bin/kitty @ --to "unix:\$f" ls >/dev/null 2>&1; then
              exec ${pkgs.kitty}/bin/kitty -1 "\$@"
            fi
          done
          sleep 0.1
        done
        ${pkgs.util-linux}/bin/flock -x 8
      fi

      # A non-empty snapshot means a cold restore may follow: publish the
      # planned-generation guard right after taking restore.lock, before any
      # cleanup. That token is the only one; nothing later invents another or
      # falls back to an older current pointer.
      restore_token=""
      if [ -s "\$snap" ]; then
        if ! restore_token="\$(
          ${kittyRestoreSession}/bin/kitty-restore-session --begin-restore
        )"; then
          echo "kitty: could not create the cold-restore guard; preserving prior state" >&2
          ${pkgs.util-linux}/bin/flock -u 8
          exec 8>&-
          exec ${pkgs.kitty}/bin/kitty -1 "\$@"
        fi
        export KITTY_RESTORE_GENERATION="\$restore_token"
        if [ "\''${KITTY_RESTORE_TEST:-}" = 1 ] \
            && [ -n "\''${KITTY_RESTORE_TEST_PAUSE_AFTER_GUARD:-}" ]; then
          : > "\$KITTY_RESTORE_TEST_PAUSE_AFTER_GUARD"
          while [ ! -e "\$KITTY_RESTORE_TEST_PAUSE_AFTER_GUARD.release" ]; do
            sleep 0.01
          done
        fi
      fi

      # Probe each socket: a crash leaves stale /tmp/kitty.sock-PID files
      # behind. Not pgrep: this wrapper's comm is kitty too.
      shopt -s nullglob
      live=0
      sockets_seen=0
      for f in /tmp/kitty.sock-*; do
        [ -S "\$f" ] || continue
        sockets_seen=1
        if ${pkgs.kitty}/bin/kitty @ --to "unix:\$f" ls >/dev/null 2>&1; then
          live=1
          break
        fi
        rm -f "\$f"
      done
      if [ "\$live" -eq 1 ] && [ -n "\$restore_token" ]; then
        if ! ${kittyRestoreSession}/bin/kitty-restore-session \
            --cancel-restore "\$restore_token"; then
          echo "kitty: live-instance guard cleanup failed; leaving restore incomplete" >&2
        fi
        unset KITTY_RESTORE_GENERATION
        restore_token=""
      fi
      # Drop the TSV before the new kitty starts: window ids restart at 1 per
      # instance, so old rows would alias onto fresh panes until SessionStart
      # runs. Guarded on sockets_seen=0, not live=0, so a briefly unresponsive
      # live kitty keeps its TSV.
      if [ "\$sockets_seen" -eq 0 ]; then
        rm -f "\''${XDG_CACHE_HOME:-\$HOME/.cache}/kitty-session/pane-sessions.tsv"
      fi
      # Same variable and default as stub_path() in kitty-restore-session. In
      # the user's cache dir, not /tmp: kitty executes the launch directives in
      # this file.
      stub="\''${KITTY_STUB_PATH:-\''${XDG_CACHE_HOME:-\$HOME/.cache}/kitty-session/stub-session}"
      if [ -s "\$snap" ] && [ "\$live" -eq 0 ]; then
        # First launch: write a stub session holding pane 0 and exec kitty on it,
        # while kitty-restore-session adds the other panes in the background; it
        # inherits fd 8 and releases the lock after the last pane. The old stub is
        # removed first and the writer runs inside an if, so a failure falls
        # through to a plain kitty.
        rm -f "\$stub"
        if ${kittyRestoreSession}/bin/kitty-restore-session --emit-stub \
             && [ -s "\$stub" ]; then
          unset KITTY_RESTORE_GENERATION
          ( ${kittyRestoreSession}/bin/kitty-restore-session \
              >/tmp/kitty-restore.log 2>&1 ) &
          # The background restore owns fd 8 now. Closing our copy lets its
          # exit, not the GUI's lifetime, define the critical section.
          exec 8>&-
          exec ${pkgs.kitty}/bin/kitty --session "\$stub" "\$@"
        fi
      fi
      unset KITTY_RESTORE_GENERATION
      ${pkgs.util-linux}/bin/flock -u 8
      exec 8>&-
      exec ${pkgs.kitty}/bin/kitty -1 "\$@"
      EOF
      chmod +x $out/bin/kitty
    '';
  };
in
{
  home.packages = [
    kittyWithSession
    kittySessionConvert
    kittySessionEnrich
    kittySessionCommit
    kittySessionSave
    kittyCopyUnwrap
    kittyPasteSmart
    claudeKittyPaneRecord
    kittyPaneRegistryWrite
    kittyPanesReflow
    kittyPaneAdd
    kittyRestoreSession
    # For the copy binds: `kitten clipboard` needs /dev/tty for OSC 52, and
    # pass_selection_to_program runs its child without a controlling terminal.
    # xclip needs no TTY.
    pkgs.xclip
  ];

  home.file.".config/kitty/kitty.conf".text = ''
    # Momentum-style kinetic scroll on the X11 touchpad. momentum_scroll is a
    # decay factor: 0 stops at once, 1 never stops.
    momentum_scroll 0.96
    pixel_scroll yes

    # Remote control for the session scripts. kitty appends `-{pid}` to this
    # path on every launch, so nothing may assume the bare path: the save
    # script globs /tmp/kitty.sock-*, and kitty exports the resolved path as
    # KITTY_LISTEN_ON.
    allow_remote_control yes
    listen_on unix:/tmp/kitty.sock

    # Middle mouse is held to dictate; releasing it must not paste
    # the primary selection. Shift+middle still pastes it.
    mouse_map middle release ungrabbed discard_event

    # Splits layout enables hsplit/vsplit launch locations
    enabled_layouts splits,stack

    confirm_os_window_close 0

    # Catches direct edits only: kitty watches the resolved /nix/store inode, so
    # home-manager's symlink swap is handled by the kittyReloadConfig activation.
    # A float: the debounce delay in seconds; negative disables.
    auto_reload_config 0.1

    # Ghostty default-dark theme port (ghostty-org/ghostty discussions #5390).
    # Off-white foreground: pure #ffffff renders harsher in kitty than in
    # ghostty.
    foreground            #ebebeb
    background            #292c33
    # Dark text on the white selection; white on white is invisible.
    selection_foreground  #1d1f21
    selection_background  #ffffff
    cursor                #ffffff
    cursor_text_color     #363a43

    # Window split dividers
    window_border_width   1.0
    active_border_color   #5c6370
    inactive_border_color #3a3d44

    # Normal colors (palette 0-7)
    color0  #1d1f21
    color1  #bf6b69
    color2  #b7bd73
    color3  #e9c880
    color4  #88a1bb
    color5  #ad95b8
    color6  #95bdb7
    color7  #c5c8c6

    # Bright colors (palette 8-15)
    color8  #666666
    color9  #c55757
    color10 #bcc95f
    color11 #e1c65e
    color12 #83a5d6
    color13 #bc99d4
    color14 #83beb1
    color15 #eaeaea

    # Font from home/jonathan.nix; 12pt matches ghostty's Linux default.
    font_family      JetBrainsMono Nerd Font Mono
    font_size        12.0
    modify_font     underline_position 1
    modify_font     underline_thickness 200%

    # kitty's default 1.7 renders thinner than ghostty; 2.0 matches its weight.
    text_composition_strategy 2.0 0

    # Ghostty Linux default = 2px each side.
    window_padding_width 2

    # ghostty dims the whole surface at 0.7; kitty fades only text, so go
    # lower.
    inactive_text_alpha 0.55

    cursor_shape block
    cursor_blink_interval 0.5

    enable_audio_bell no
    scrollback_lines 10000

    tab_bar_min_tabs 2
    tab_bar_style separator
    tab_separator "  ┃  "
    tab_bar_margin_width 0
    tab_bar_margin_height 0 0
    tab_title_template "{title}"
    # Match ghostty's GTK Adwaita tab-label weight (bolder than kitty's default).
    active_tab_font_style   bold
    inactive_tab_font_style bold

    # Keybinds — largely mirror Ghostty config (home/ghostty.nix).
    map ctrl+minus launch --location=hsplit --cwd=current
    map ctrl+w close_window
    # On kitty_mod, not plain ctrl+arrows: zsh binds the ctrl-arrow CSI
    # sequences to word movement, and kitty swallows what it binds.
    map ctrl+shift+up neighboring_window up
    map ctrl+shift+down neighboring_window down
    map ctrl+shift+left neighboring_window left
    map ctrl+shift+right neighboring_window right
    # Literal `<`, not `less`: libxkbcommon fails to dlopen on this
    # build, so named-keysym binds parse-error and never fire.
    map ctrl+< launch --location=vsplit --cwd=current
    # Swedish layout only: `*` needs shift, so this matches via kitty's shifted
    # fallback, which on a US layout loses to ctrl+shift+8 (eighth_window).
    map ctrl+* launch --location=vsplit --cwd=current
    # Add new pane via the 2x2-grid pattern (kitty-pane-add).
    map ctrl+n launch --type=background --cwd=current /etc/profiles/per-user/jonathan/bin/kitty-pane-add
    # Rearrange existing panes into that grid without respawning them
    # (kitty-panes-reflow). Plain ctrl+r stays the shell's reverse-i-search:
    # kitty matches the exact modifier set.
    map ctrl+shift+r launch --type=background --cwd=current /etc/profiles/per-user/jonathan/bin/kitty-panes-reflow
    map ctrl+t new_tab_with_cwd


    # Font zoom off: it is instance-wide with no indicator, so a stray press is
    # hard to notice. One line per Linux-reachable step.
    map kitty_mod+equal no_op
    map kitty_mod+plus no_op
    map kitty_mod+kp_add no_op
    map kitty_mod+minus no_op
    map kitty_mod+kp_subtract no_op
    # reset_font_size (kitty_mod+backspace) is left bound on purpose: the
    # recovery path for routes this list misses, e.g. kitty @ set-font-size.

    # Copy through kitty-copy-unwrap, which rejoins TUI hanging-indent wraps so a
    # pasted command runs as one line. The selection is $0 of sh -c; printf %s
    # adds no newline.
    map ctrl+shift+c pass_selection_to_program sh -c 'printf %s "$0" | kitty-copy-unwrap | xclip -selection clipboard -in'
    # Same copy on ctrl+c. With nothing selected copy_or_noop returns True, which
    # kitty reads as unhandled, so the key reaches the application and still
    # interrupts. With a selection, the unwrapped copy overwrites the raw one and
    # clear_selection keeps a stale selection from swallowing the next interrupt.
    map ctrl+c combine : copy_or_noop : pass_selection_to_program sh -c 'printf %s "$0" | kitty-copy-unwrap | xclip -selection clipboard -in' : clear_selection
    # Escape hatch, no transform: for uniformly indented multi-line bodies the
    # unwrap heuristic would collapse.
    map ctrl+shift+alt+c copy_to_clipboard

    # Newlines paste byte-for-byte. `confirm` keeps kitty's prompt for payloads
    # with control codes; shells hold a bracketed paste in the buffer without
    # running it.
    paste_actions quote-urls-at-prompt,confirm
    # Not paste_from_clipboard, which reads text/plain only, so an image-only
    # clipboard would paste nothing. --allow-remote-control gives
    # kitty-paste-smart its channel back to kitty. A launch whose target is
    # missing swallows the key silently; tests/kitty.nix checks it.
    map ctrl+v launch --type=background --allow-remote-control ${kittyPasteSmart}/bin/kitty-paste-smart
  '';

  # Periodic snapshot — survives crashes, kernel panics, power loss.
  systemd.user.services.kitty-session-save = {
    Unit.Description = "Snapshot kitty session state";
    Service = {
      Type = "oneshot";
      ExecStart = "${kittySessionSave}/bin/kitty-session-save";
    };
  };

  systemd.user.timers.kitty-session-save = {
    Unit.Description = "Snapshot kitty session every minute";
    Timer = {
      OnBootSec = "30s";
      # Shared with the collapse guard's grace window.
      OnUnitActiveSec = "${toString saveIntervalSeconds}s";
      AccuracySec = "10s";
    };
    Install.WantedBy = [ "timers.target" ];
  };

  # Reload every running kitty after activation, because auto_reload_config
  # misses home-manager's symlink swap. Best-effort: no kitty is a no-op, and
  # one socket's failure does not abort activation. After linkGeneration so the
  # new kitty.conf is in place.
  home.activation.kittyReloadConfig =
    lib.hm.dag.entryAfter [ "linkGeneration" ] (import ../lib/script.nix ./activation-kitty-reload-config.sh {
      kitty = pkgs.kitty;
    });

  # Final snapshot at logout, when graphical-session.target stops. Accepted
  # race: kitty is tearing down, so ls may miss panes, and a drop smaller than
  # a halving commits. The history ring keeps the freshest snapshot per pane
  # count; copy the prior one back over snapshot.json, for six panes:
  #   history/snapshot-*-6p.json
  systemd.user.services.kitty-session-save-on-logout = {
    Unit = {
      Description = "Snapshot kitty session at logout";
      PartOf = [ "graphical-session.target" ];
    };
    Service = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.coreutils}/bin/true";
      ExecStop = "${kittySessionSave}/bin/kitty-session-save";
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };
}
