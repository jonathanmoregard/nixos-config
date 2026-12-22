# vm-kitty: kitty session save/restore end to end, catching what the no-op
# path masks: socket-path mismatches, invalid session-file directives,
# wrapper-detection bugs, missing --session injection on first launch.
#
# Uses home/_test-kitty.nix, so only home/jonathan.nix and home/kitty.nix are
# in the HM closure and other home edits leave this lane's drvPath unchanged.
#
# Run: nix build .#checks.x86_64-linux.vm-kitty -L
{ pkgs, inputs }:
let
  # Phase A: TUI hanging-indent unwrap. Runs the exact pipeline the
  # ctrl+shift+c binding invokes (home/kitty.nix) with xclip replaced by a
  # file: as a sink in this VM, xclip daemonises and hangs the pipe.
  testCopyPipeline = pkgs.writeShellScript "vm-kitty-test-copy-pipeline" (builtins.readFile ./vm-kitty-test-copy-pipeline.sh);

  # Poll, never sleep a fixed span: a loaded CI runner reaches conditions late.
  # $1 = tenths of a second to keep trying; the rest is the condition as a
  # string, re-run through `eval` on each attempt.
  waitForSh = ''
    wait_for() {
      tries=$1
      shift
      n=0
      while [ "$n" -lt "$tries" ]; do
        if eval "$*" >/dev/null 2>&1; then return 0; fi
        sleep 0.1
        n=$((n + 1))
      done
      return 1
    }
  '';

  # Shared by Phase A3 and A4. XTEST delivers to the focused window, so focus
  # is set and then checked: a key sent to the wrong window would read as a
  # missing interrupt. The window count is polled because the previous phase
  # may still be tearing its kitty down.
  focusKittySh = ''
    focus_one_kitty() {
      n=0
      wid=""
      while [ "$n" -lt 300 ]; do
        wid=$($XDOTOOL search --onlyvisible --class kitty || true)
        if [ "$(printf '%s\n' "$wid" | grep -c . || true)" = 1 ]; then
          break
        fi
        sleep 0.1
        n=$((n + 1))
      done
      count=$(printf '%s\n' "$wid" | grep -c . || true)
      if [ "$count" -ne 1 ]; then
        echo "FAIL: expected exactly 1 kitty window to focus, found $count" >&2
        return 1
      fi
      # windowactivate needs a WM advertising _NET_ACTIVE_WINDOW; on a bare X
      # server it exits 1, which `set -e` turns into a silent abort.
      # windowfocus (XSetInputFocus) needs no WM.
      $XDOTOOL windowactivate --sync "$wid" 2>/dev/null \
        || $XDOTOOL windowfocus --sync "$wid" 2>/dev/null \
        || true
      focused=$($XDOTOOL getwindowfocus 2>/dev/null || echo none)
      if [ "$focused" != "$wid" ]; then
        echo "FAIL: could not focus the test window ($focused != $wid), so" \
             "the keypress would have gone somewhere other than the pane" >&2
        return 1
      fi
    }
  '';

  # Phase A3: the ctrl+c interrupt, behaviourally: whether it survives depends
  # on copy_or_noop's return value and dispatch_action's passthrough protocol,
  # not on config. A real X keypress, because `kitty @ send-key` does not
  # re-enter the keymap.
  interruptObserverPy = pkgs.writeText "vm-kitty-interrupt-observer.py" ''
    """Records whether a SIGINT arrived.

    Stays in canonical mode without the kitty keyboard protocol, so ctrl+c comes
    as the 0x03 byte that the line discipline turns into SIGINT, as for a shell.
    """
    import signal
    import sys
    import time

    out = sys.argv[1]
    ready = sys.argv[2]


    def record(signum, frame):
        with open(out, "w") as f:
            f.write("INTERRUPTED")
        sys.exit(0)


    signal.signal(signal.SIGINT, record)
    with open(out, "w") as f:
        f.write("NOTHING")
    # Written last: the harness waits for this before pressing the key, so a
    # slow interpreter start cannot be mistaken for a swallowed interrupt.
    with open(ready, "w") as f:
        f.write("READY")
    deadline = time.time() + 30.0
    while time.time() < deadline:
        time.sleep(0.1)
  '';

  interruptTest = pkgs.writeShellScript "vm-kitty-interrupt" (import ../lib/script.nix ./vm-kitty-interrupt.sh {
    kitty = pkgs.kitty;
    xdotool = pkgs.xdotool;
    waitForSh = waitForSh;
    focusKittySh = focusKittySh;
    python3 = pkgs.python3;
    interruptObserverPy = interruptObserverPy;
  });

  # Phase A4: `clear_selection` stops a stale selection from swallowing the
  # next ctrl+c. Press 1, with a selection, is consumed by the copy; press 2
  # must interrupt. The selection is confirmed with `kitty @ get-text --extent
  # selection` first, so a failed drag reads as an instrument failure. The
  # drag is window-relative because the VM session has a window manager.
  selectObserverPy = pkgs.writeText "vm-kitty-select-observer.py" ''
    """Prints selectable text, then counts the SIGINTs that arrive: press 1 must
    not interrupt, press 2 must. Canonical mode, as in interruptObserverPy.
    """
    import signal
    import sys
    import time

    out = sys.argv[1]
    ready_path = sys.argv[2]
    count = 0


    def record(signum, frame):
        global count
        count += 1
        with open(out, "w") as f:
            f.write("INTERRUPTS=%d" % count)


    signal.signal(signal.SIGINT, record)
    # Several rows, so a coarse drag cannot miss the text.
    for i in range(5):
        print("SELECTME-%d-SELECTME-SELECTME-SELECTME" % i, flush=True)
    with open(out, "w") as f:
        f.write("INTERRUPTS=0")
    with open(ready_path, "w") as f:
        f.write("READY")
    deadline = time.time() + 40.0
    while time.time() < deadline:
        time.sleep(0.05)
  '';

  selectionTest = pkgs.writeShellScript "vm-kitty-selection-interrupt" (import ../lib/script.nix ./vm-kitty-selection-interrupt.sh {
    kitty = pkgs.kitty;
    xdotool = pkgs.xdotool;
    waitForSh = waitForSh;
    focusKittySh = focusKittySh;
    python3 = pkgs.python3;
    selectObserverPy = selectObserverPy;
  });

  # Phase A2: the ctrl+v decision, behaviourally (configParseProbe only proves
  # the binding reaches a runnable decider). Drives it as kitty does and reads
  # the pane with a raw-mode reader that negotiated the kitty keyboard
  # protocol: a delivered key arrives as \x1b[118;5u, a paste as the token.
  # Not `cat -v`: in canonical mode the line discipline eats ctrl+V as VLNEXT.
  pasteObserverPy = pkgs.writeText "vm-kitty-paste-observer.py" ''
    """Records the bytes the pane receives, in raw mode with the kitty keyboard
    protocol's disambiguate flag pushed, as claude-code does.

    Writes READY only after kitty has answered a CSI ?u query, which proves it
    processed the push. An open socket does not: `send-key` encodes for the
    window's current mode, so an early key arrives as 0x16 and the canonical tty
    eats it as VLNEXT. The reply is read here so that it is not taken for the key
    under test. Without a reply there is no READY, and the harness fails.
    """
    import os
    import select
    import sys
    import termios
    import time
    import tty

    out = sys.argv[1]
    ready_path = sys.argv[2]
    fd = sys.stdin.fileno()
    saved = termios.tcgetattr(fd)
    buf = b""
    # Before READY, so that READY implies the result file exists.
    with open(out, "w") as f:
        f.write("NOTHING")
    try:
        tty.setraw(fd)
        sys.stdout.write("\x1b[>1u")
        sys.stdout.write("\x1b[?u")
        sys.stdout.flush()
        reply = b""
        hs_deadline = time.time() + 10.0
        while time.time() < hs_deadline:
            r, _, _ = select.select([fd], [], [], 0.2)
            if not r:
                continue
            chunk = os.read(fd, 4096)
            if not chunk:
                break
            reply += chunk
            if reply.endswith(b"u"):
                break
        if reply.endswith(b"u"):
            with open(ready_path, "w") as f:
                f.write("READY")
        deadline = time.time() + 20.0
        while time.time() < deadline:
            ready, _, _ = select.select([fd], [], [], 0.2)
            if not ready:
                continue
            data = os.read(fd, 4096)
            if not data:
                break
            buf += data
            with open(out, "w") as f:
                f.write(repr(buf))
    finally:
        sys.stdout.write("\x1b[<u")
        sys.stdout.flush()
        termios.tcsetattr(fd, termios.TCSADRAIN, saved)
        with open(out, "w") as f:
            f.write(repr(buf) if buf else "NOTHING")
  '';

  pasteDecisionTest = pkgs.writeShellScript "vm-kitty-paste-decision" (import ../lib/script.nix ./vm-kitty-paste-decision.sh {
    kitty = pkgs.kitty;
    waitForSh = waitForSh;
    python3 = pkgs.python3;
    pasteObserverPy = pasteObserverPy;
  });

  # Run through `kitty +runpy` so kitty's own loader checks the options. Must
  # call the raw kitty binary: the session-restoring wrapper does not pass
  # `+runpy` through and opens a terminal until the test times out.
  configParseProbe = pkgs.writeShellScript "vm-kitty-config-parse-probe" (import ../lib/script.nix ./vm-kitty-config-parse-probe.sh {
    coreutils = pkgs.coreutils;
    kitty = pkgs.kitty;
    configParseProbePy = configParseProbePy;
  });

  # The config path arrives via $KITTY_CONF to keep the shell quoting flat.
  configParseProbePy = pkgs.writeText "vm-kitty-config-parse-probe.py" ''
    import os
    import sys

    from kitty.config import load_config
    from kitty.options.utils import parse_shortcut
    from kitty.keys import get_shortcut
    from kitty.boss import Boss
    from kitty.tabs import Tab
    from kitty.window import Window
    from kitty.fast_data_types import (
        KeyEvent,
        GLFW_MOD_CONTROL,
        GLFW_MOD_SHIFT,
    )

    bad = []
    opts = load_config(os.environ["KITTY_CONF"], accumulate_bad_lines=bad)
    for b in bad:
        print(
            f"kitty.conf line {b.number}: {b.line!r} -> {b.exception}",
            file=sys.stderr,
        )
    if bad:
        print(
            f"FAIL: kitty rejected {len(bad)} config line(s). kitty starts "
            "anyway and shows an error overlay window, so this would "
            "otherwise only surface as an off-by-N window count.",
            file=sys.stderr,
        )
        sys.exit(1)
    print("config parses clean under the deployed kitty")

    # Asserted against the keymap kitty builds, not by grepping kitty.conf: a
    # `map` line can parse to "unknown key, ignoring" and never fire. Last entry
    # per key wins, since user binds append to kitty's defaults.
    keymap = opts.keyboard_modes[""].keymap

    # No helper function anywhere below: `kitty +runpy` exec()s this
    # inside a function frame, so these names are frame locals with no
    # closure cells and a nested def would NameError at call time.
    PANE_FOCUS = {
        "ctrl+shift+up": "neighboring_window up",
        "ctrl+shift+down": "neighboring_window down",
        "ctrl+shift+left": "neighboring_window left",
        "ctrl+shift+right": "neighboring_window right",
    }
    # Must reach the shell: zsh binds these to word movement.
    MUST_FALL_THROUGH = ("ctrl+left", "ctrl+right", "ctrl+up", "ctrl+down")
    ZOOM_STEPS = (
        "ctrl+shift+equal",
        "ctrl+shift+plus",
        "ctrl+shift+kp_add",
        "ctrl+shift+minus",
        "ctrl+shift+kp_subtract",
    )
    ZOOM_RESET = "ctrl+shift+backspace"
    # Kitty's own defaults, not declared in home/kitty.nix: the only route to
    # tab navigation, since ctrl+shift+left/right focus panes.
    TAB_NAV = {
        "ctrl+tab": "next_tab",
        "ctrl+shift+tab": "previous_tab",
    }
    VSPLIT = "launch --location=vsplit --cwd=current"
    VSPLIT_KEYS = ("ctrl+<", "ctrl+*")
    # The se keypress that produces `*`. Dispatched for real further
    # down, because ctrl+* matches only via kitty's shifted fallback and
    # a bind on the exact ctrl+shift+' would starve it while the bind
    # itself still looked correct.
    STAR_EVENT_KEY = ord("'")
    STAR_EVENT_SHIFTED = ord("*")

    eff = {}
    for spec in (
        list(PANE_FOCUS) + list(MUST_FALL_THROUGH) + list(ZOOM_STEPS)
        + list(VSPLIT_KEYS) + list(TAB_NAV) + [ZOOM_RESET]
    ):
        defs = keymap.get(parse_shortcut(spec))
        eff[spec] = defs[-1].definition if defs else None

    errors = []

    for spec, want in PANE_FOCUS.items():
        got = eff[spec]
        if got is None:
            errors.append(f"{spec}: NOT BOUND (want {want!r})")
        elif got != want:
            errors.append(f"{spec}: resolves to {got!r}, want {want!r}")

    for spec in MUST_FALL_THROUGH:
        got = eff[spec]
        if got is not None:
            errors.append(
                f"{spec}: bound to {got!r}; must stay UNBOUND so the "
                "ctrl-arrow CSI sequence reaches the shell (zsh word movement)"
            )

    for spec in ZOOM_STEPS:
        got = eff[spec]
        if got is None:
            errors.append(
                f"{spec}: absent from keymap -- its `no_op` line did not parse"
            )
        elif got != "":
            errors.append(
                f"{spec}: resolves to {got!r}, want no_op (font zoom disabled)"
            )

    if eff[ZOOM_RESET] != "change_font_size all 0":
        errors.append(
            f"{ZOOM_RESET}: resolves to {eff[ZOOM_RESET]!r}, want "
            "'change_font_size all 0' -- reset must stay bound as the "
            "font-size recovery path"
        )

    for spec, want in TAB_NAV.items():
        got = eff[spec]
        if got is None:
            errors.append(
                f"{spec}: NOT BOUND (want {want!r}) -- this is kitty's own "
                "default, and since ctrl+shift+left/right took pane focus "
                f"it is the ONLY remaining way to reach {want}"
            )
        elif got != want:
            errors.append(f"{spec}: resolves to {got!r}, want {want!r}")

    for spec in VSPLIT_KEYS:
        got = eff[spec]
        if got is None:
            errors.append(f"{spec}: NOT BOUND (want {VSPLIT!r})")
        elif got != VSPLIT:
            errors.append(f"{spec}: resolves to {got!r}, want {VSPLIT!r}")

    # The keypress, not the bind: see STAR_EVENT_* above.
    star_ev = KeyEvent(
        key=STAR_EVENT_KEY,
        shifted_key=STAR_EVENT_SHIFTED,
        mods=GLFW_MOD_CONTROL | GLFW_MOD_SHIFT,
    )
    star_hit = get_shortcut(keymap, star_ev)
    star_got = star_hit[-1].definition if star_hit else None
    if star_got != VSPLIT:
        errors.append(
            "pressing ctrl+shift+' (what types ctrl+* on the se layout) "
            f"dispatches to {star_got!r}, want {VSPLIT!r}. The bind can be "
            "present and still never fire: it matches only via kitty's "
            "shifted fallback, which is skipped when anything claims the "
            "exact ctrl+shift+' first"
        )

    # Resolved into actions, not compared as strings: kitty loads an unknown
    # action name silently and swallows the key at dispatch, so a typo in the
    # ctrl+c chain would cost the interrupt unreported.
    CTRL_C_CHAIN = (
        "copy_or_noop",
        "pass_selection_to_program",
        "clear_selection",
    )
    CTRL_V_CHAIN = ("launch",)

    resolved = {}
    for spec in ("ctrl+c", "ctrl+shift+c", "ctrl+v"):
        defs = keymap.get(parse_shortcut(spec))
        if not defs:
            errors.append(f"{spec}: NOT BOUND")
            continue
        try:
            acts = opts.alias_map.resolve_aliases(defs[-1].definition, "map")
        except Exception as exc:
            # An unknown action name passes kitty's loader and raises only here.
            # Caught so the error names the key that lost its binding.
            errors.append(
                f"{spec}: definition {defs[-1].definition!r} does not "
                f"resolve ({exc}), so the key is silently swallowed"
            )
            continue
        resolved[spec] = acts
        for a in acts:
            live = False
            if hasattr(Boss, a.func):
                live = True
            if hasattr(Tab, a.func):
                live = True
            if hasattr(Window, a.func):
                live = True
            if not live:
                errors.append(
                    f"{spec}: no such action as {a.func!r}, so the key is "
                    "silently swallowed -- the config parses clean and "
                    "kitty reports nothing"
                )

    funcs = {}
    for spec in resolved:
        chain = []
        for a in resolved[spec]:
            chain.append(a.func)
        funcs[spec] = tuple(chain)

    if "ctrl+c" in funcs and funcs["ctrl+c"] != CTRL_C_CHAIN:
        errors.append(
            f"ctrl+c resolves to {funcs['ctrl+c']}, want {CTRL_C_CHAIN} -- "
            "without copy_or_noop first the key never reaches the "
            "application and nothing interrupts, and without "
            "clear_selection a stale selection swallows every further "
            "interrupt"
        )
    if "ctrl+v" in funcs and funcs["ctrl+v"] != CTRL_V_CHAIN:
        errors.append(
            f"ctrl+v resolves to {funcs['ctrl+v']}, want {CTRL_V_CHAIN} -- "
            "paste_from_clipboard alone reads text/plain only, so an "
            "image-only clipboard pastes nothing and the application never "
            "sees the key either"
        )

    # The launch must carry both flags and point at something runnable: a
    # missing or non-executable target swallows the key silently, and without
    # --allow-remote-control the script gets no KITTY_LISTEN_ON to reach kitty.
    v_args = []
    for a in resolved.get("ctrl+v") or ():
        if a.func == "launch":
            v_args = list(a.args)
    if "ctrl+v" in funcs:
        if "--type=background" not in v_args:
            errors.append(
                f"ctrl+v launch lacks --type=background: {v_args!r} -- any "
                "other type opens a window on every paste"
            )
        if "--allow-remote-control" not in v_args:
            errors.append(
                f"ctrl+v launch lacks --allow-remote-control: {v_args!r} -- "
                "without it the script has no channel back to its own kitty "
                "and every paste is a silent no-op"
            )
        prog = v_args[-1] if v_args else ""
        if not prog.startswith("/"):
            errors.append(
                f"ctrl+v launch target {prog!r} is not an absolute path"
            )
        elif not os.path.exists(prog):
            errors.append(
                f"ctrl+v launch target {prog} does not exist, so the key is "
                "swallowed with no error anywhere"
            )
        elif not os.access(prog, os.X_OK):
            errors.append(
                f"ctrl+v launch target {prog} is not executable, so the key "
                "is swallowed with no error anywhere"
            )

    # Same pipeline on both keys, asserted by comparing them rather than
    # by restating it: ctrl+c must put the unwrapped text on the clipboard,
    # not the raw selection copy_or_noop leaves there first.
    cc_args = None
    for a in resolved.get("ctrl+c") or ():
        if a.func == "pass_selection_to_program":
            cc_args = a.args
    cs_args = None
    for a in resolved.get("ctrl+shift+c") or ():
        if a.func == "pass_selection_to_program":
            cs_args = a.args
    if cs_args is None:
        errors.append(
            "ctrl+shift+c no longer runs pass_selection_to_program, so the "
            "unwrap filter is gone"
        )
    elif cc_args != cs_args:
        errors.append(
            f"ctrl+c pipes the selection through {cc_args!r} but "
            f"ctrl+shift+c uses {cs_args!r} -- the two copy keys would put "
            "different text on the clipboard"
        )

    if errors:
        for e in errors:
            print("FAIL: " + e, file=sys.stderr)
        sys.exit(1)
    print(
        "keymap correct: kitty_mod+arrows move pane focus, ctrl+tab and "
        "ctrl+shift+tab still switch tabs, plain ctrl+arrows free for the "
        "shell, font-zoom steps disabled, reset still reachable, both "
        "ctrl+< and ctrl+* vsplit -- the latter checked by dispatching a "
        "real ctrl+shift+' keypress -- and ctrl+c / ctrl+v copy and paste "
        "through dispatchable actions, ctrl+c keeping its interrupt and "
        "ctrl+v launching an executable decider that can reach its own kitty"
    )
  '';

  # A real long-lived foreground process named `codex`. A shell wrapper
  # would make kitty report its child (`sleep`) instead, weakening the
  # restore-settlement assertion into an argv fixture rather than behavior.
  testCodex = pkgs.writeCBin "codex" ''
    #include <signal.h>
    #include <unistd.h>

    int main(void) {
      for (;;) pause();
    }
  '';

  # Stand-in for a headless Claude subagent sharing the Codex pane's PTY.
  testClaude = pkgs.writeCBin "claude" ''
    #include <signal.h>
    #include <unistd.h>

    int main(void) {
      for (;;) pause();
    }
  '';

  # Keep this parent shell alive while its foreground Codex child runs. The
  # background Claude child is forked first, giving live `kitty @ ls` the
  # observed order: headless Claude before root Codex in one pane.
  testMixedAgentPane = pkgs.writeShellScriptBin "mixed-agent-pane" (import ../lib/script.nix ./mixed-agent-pane.sh {
    testClaude = testClaude;
    testCodex = testCodex;
  });
in
(import ./lib/common.nix { inherit pkgs inputs; }).mkFeatureTest {
  name = "vm-kitty";
  hm = ../home/_test-kitty.nix;
  extraModules = [
    ({ pkgs, ... }: {
      services.xserver = {
        enable = true;
        displayManager.lightdm.enable = true;
        # Bare xterm session (no Cinnamon, no full WM) — kitty just needs
        # a DISPLAY to attach to. Registers `none+xterm` as a session.
        desktopManager.xterm.enable = true;
      };
      services.displayManager.autoLogin = {
        enable = true;
        user = "jonathan";
      };
      services.displayManager.defaultSession = "xterm";
      environment.systemPackages = with pkgs; [ jq findutils testCodex ];
    })
  ];
  testScript = ''
    import json
    import shlex

    workstation.wait_for_unit("multi-user.target")
    workstation.wait_for_unit("home-manager-jonathan.service")
    workstation.wait_for_unit("default.target", "jonathan")

    # Copy and paste both preserve embedded newlines, so a multi-line command
    # round-trips byte for byte through the X11 clipboard.
    kitty_conf = "/home/jonathan/.config/kitty/kitty.conf"
    # No `tr -d` in the ctrl+shift+c binding. Anchored on `^map` so a comment
    # mentioning `tr -d` does not match.
    workstation.fail(
        f"grep -qE '^map ctrl\\+shift\\+c.*tr -d' {kitty_conf}"
    )
    # paste_actions has no replace-newline.
    workstation.fail(
        f"grep -qE '^paste_actions .*replace-newline' {kitty_conf}"
    )
    # Safety invariant: paste_actions keeps the confirm prompt for
    # control-code-containing payloads.
    workstation.succeed(
        f"grep -qE '^paste_actions .*confirm' {kitty_conf}"
    )

    # Whole-config parse guard. kitty starts fine on a bad directive and opens
    # an "Errors parsing configuration" overlay window, which surfaces only
    # phases later as an inflated window count. Ask kitty's own loader, which
    # names the offending line.
    workstation.succeed(
        f"su jonathan -c 'KITTY_CONF={kitty_conf} ${configParseProbe}'"
    )

    # On a fresh-home VM boot, lingering can start the user manager before HM
    # links its user units, so HM skips its reload. Production activation always
    # has a running manager, so converge that here after checking the
    # enablement link exists.
    user_systemctl = "systemctl --machine=jonathan@.host --user"
    workstation.succeed(
        f"{user_systemctl} is-enabled --quiet kitty-session-save.timer"
    )
    workstation.succeed(f"{user_systemctl} daemon-reload")
    workstation.succeed(f"{user_systemctl} start kitty-session-save.timer")
    workstation.succeed(
        f"{user_systemctl} is-active --quiet kitty-session-save.timer"
    )

    # Save script no-ops cleanly when no kitty is running
    workstation.succeed("su - jonathan -c kitty-session-save")
    workstation.succeed("test -d /home/jonathan/.cache/kitty-session")
    workstation.fail("test -f /home/jonathan/.cache/kitty-session/snapshot.json")

    # Convert script processes empty JSON array → empty session file
    workstation.succeed(
        "su - jonathan -c 'printf %s \"[]\" | kitty-session-convert > /tmp/empty.session'"
    )

    # === Positive-path e2e: full save → kill → restore cycle ===
    workstation.wait_for_x()

    # === Multi-line copy round-trip (Phase A, shell pipeline) ===
    # Passes a known multi-line string as $0, as kitty's
    # pass_selection_to_program does, and compares the xclip readback byte for
    # byte. A failure means a transform was added to the ctrl+shift+c binding.
    workstation.succeed(
        "su jonathan -c 'DISPLAY=:0 ${testCopyPipeline}'"
    )

    # === ctrl+v decision (Phase A2) ===
    # An image clipboard must hand the real keypress to the application (only
    # claude-code can paste an image), a text clipboard must paste the text.
    print("[paste-decision]\n" + workstation.succeed(
        "su jonathan -c 'DISPLAY=:0 ${pasteDecisionTest}'"
    ))

    # === ctrl+c interrupt (Phase A3: the key still reaches the program) ===
    print("[interrupt]\n" + workstation.succeed(
        "su jonathan -c 'DISPLAY=:0 ${interruptTest}'"
    ))

    # === ctrl+c after a copy (Phase A4: clear_selection earns its place) ===
    print("[selection-interrupt]\n" + workstation.succeed(
        "su jonathan -c 'DISPLAY=:0 ${selectionTest}'"
    ))

    # Helper: glob discovers the live socket regardless of kitty's PID.
    sock_cmd = (
        'sock=$(find /tmp -maxdepth 1 -name "kitty.sock-*" -type s '
        '2>/dev/null | head -1); '
        '[ -n "$sock" ] && kitty @ --to unix:$sock'
    )

    # --- Phase 1: kitty + 3 extra windows (4 total), each with a distinct cwd
    # and long-running command. ---
    workstation.succeed(
        "su jonathan -c 'DISPLAY=:0 nohup kitty -1 --detach "
        ">/tmp/kitty-launch.log 2>&1' &"
    )
    # Under host load kitty needs up to a minute to start its socket.
    workstation.wait_until_succeeds(
        f"su jonathan -c '{sock_cmd} ls >/dev/null'", timeout=60
    )

    # home-manager activation repoints the kitty.conf symlink at a new store
    # path, and `auto_reload_config` watches the old inode, so a running kitty
    # never notices. This replays the `kitty @ load-config` loop of
    # home.activation.kittyReloadConfig (home/kitty.nix) after a symlink swap.
    kitty_conf = "/home/jonathan/.config/kitty/kitty.conf"
    orig_target = workstation.succeed(f"readlink {kitty_conf}").strip()
    # A mutated copy of the config; magenta #ff00ff is not in the deployed
    # palette.
    workstation.succeed(
        f"cp -L {kitty_conf} /tmp/kitty-mutated.conf && "
        "chmod u+w /tmp/kitty-mutated.conf && "
        "sed -i 's/^foreground.*$/foreground #ff00ff/' /tmp/kitty-mutated.conf"
    )
    # Atomic symlink swap — same operation home-manager activation performs.
    workstation.succeed(
        f"su jonathan -c 'ln -sfT /tmp/kitty-mutated.conf {kitty_conf}'"
    )
    # auto_reload_config does not fire on a symlink-target swap; 3 s gives a
    # rogue watcher time to misbehave.
    workstation.sleep(3)
    workstation.fail(
        f"su jonathan -c '{sock_cmd} get-colors' | "
        "grep -qE '^foreground[[:space:]]+#?ff00ff'"
    )
    # The loop home.activation.kittyReloadConfig (home/kitty.nix) runs.
    workstation.succeed(
        "su jonathan -c '"
        "for sock in /tmp/kitty.sock-*; do "
        "  [ -S \"$sock\" ] || continue; "
        "  kitty @ --to \"unix:$sock\" load-config 2>/dev/null || true; "
        "done'"
    )
    # Reload is synchronous to the @ call; the wait only absorbs scheduling
    # jitter.
    workstation.wait_until_succeeds(
        f"su jonathan -c '{sock_cmd} get-colors' | "
        "grep -qE '^foreground[[:space:]]+#?ff00ff'",
        timeout=5,
    )
    # Restore the deployed config and palette for the save/restore phases; this
    # also proves the reload works both ways.
    workstation.succeed(
        f"su jonathan -c 'ln -sfT {orig_target} {kitty_conf}'"
    )
    workstation.succeed(
        "su jonathan -c '"
        "for sock in /tmp/kitty.sock-*; do "
        "  [ -S \"$sock\" ] || continue; "
        "  kitty @ --to \"unix:$sock\" load-config 2>/dev/null || true; "
        "done'"
    )
    workstation.wait_until_succeeds(
        f"su jonathan -c '{sock_cmd} get-colors' | "
        "grep -qE '^foreground[[:space:]]+#?ebebeb'",
        timeout=5,
    )

    # === Multi-line paste behaviour ===
    # Paste is governed by kitty's `paste_actions`, checked in kitty.conf at the
    # start of this script. No live-paste round trip: xclip in this VM has no
    # clipboard manager to hand off to and daemonises forever.
    sleep_bin = "/run/current-system/sw/bin/sleep"
    claude_bin = "${testClaude}/bin/claude"
    codex_bin = "${testCodex}/bin/codex"
    mixed_agent_bin = "${testMixedAgentPane}/bin/mixed-agent-pane"
    codex_sid = "77777777-aaaa-4777-8777-777777777777"
    panes = [
        ("/tmp", "11111"),
        ("/var", "22222"),
    ]
    # Two ordinary commands plus a no-hook Codex root sharing its PTY with a
    # headless Claude scorer; with the default first window, 4 panes in a 2x2.
    for cwd, magic in panes:
        workstation.succeed(
            "su jonathan -c "
            f"'kitty-pane-add --cwd {cwd} -- {sleep_bin} {magic}'"
        )
    workstation.succeed(
        "su jonathan -c "
        f"'kitty-pane-add --cwd /etc -- {mixed_agent_bin} {codex_sid}'"
    )
    workstation.wait_until_succeeds(
        f"su jonathan -c '{sock_cmd} ls' | "
        "jq -e '[.[].tabs[].windows[]] | length == 4'",
        timeout=15,
    )
    # Wait for all 4 windows to register.
    workstation.wait_until_succeeds(
        f"su jonathan -c '{sock_cmd} ls' | "
        "jq -e '[.[].tabs[].windows[]] | length == 4'",
        timeout=15,
    )
    # Pane 0 runs a command of its own: left as the login shell it would look
    # exactly like the shell --exec-pane0 opens when it refuses, and phase 5b
    # could not tell the two apart. `exec` keeps the pid, so phase 6's respawn
    # comparison is unaffected.
    pane0_magic = "44444"
    workstation.succeed(
        "su jonathan -c '" + sock_cmd
        + ' send-text --match id:1 "exec ' + sleep_bin + " "
        + pane0_magic + '\\n"' + "'"
    )
    # Sent once: the pty buffers input until the shell reads it. The long wait
    # covers the first interactive zsh in a cold VM, which runs compinit and the
    # whole rc chain first and can take over a minute.
    workstation.wait_until_succeeds(
        "su jonathan -c '" + sock_cmd + " ls' | "
        "jq -e '[.[].tabs[].windows[].cmdline | join(\" \")] | "
        'any(. == "' + sleep_bin + " " + pane0_magic + "\")'",
        timeout=300,
    )
    print("[diag] pane 0 after exec:\n" + workstation.succeed(
        "su jonathan -c '" + sock_cmd + " ls' | "
        "jq -c '[.[].tabs[].windows[] | {id, cmdline}]'"
    ))
    workstation.succeed(f"su jonathan -c '{sock_cmd} ls > /tmp/ls-before.json'")
    print("[diag] before save:\n" + workstation.succeed("cat /tmp/ls-before.json"))

    # Real Kitty discovery must show both agents on one PTY with the headless
    # one first; otherwise the restore could pass without that process order.
    workstation.succeed(
        "jq -e --arg claude '" + claude_bin
        + "' --arg codex '" + codex_bin
        + "' --arg sid '" + codex_sid + "' '"
        "[.[].tabs[].windows[].foreground_processes "
        "| map(.cmdline) as $cmds "
        "| select($cmds[1] == [$claude, \"--model\", \"haiku\", "
        "\"--max-turns\", \"20\", \"--print\", \"score-proposals\"] "
        "and $cmds[2] == [$codex, \"resume\", $sid])] "
        "| length == 1' /tmp/ls-before.json"
    )

    # Model the durable no-hook binding that the restore bootstrap itself
    # must recreate. The live foreground argv selects exactly one window;
    # writing a guessed or cwd-matched ID would let this test pass while the
    # next save silently attached the thread to the wrong pane.
    workstation.succeed(
        "su jonathan -c '"
        + sock_cmd
        + " ls' | jq -r --arg codex '"
        + codex_bin
        + "' --arg sid '"
        + codex_sid
        + "' '[.[].tabs[].windows[] | select("
        + ".foreground_processes[]?.cmdline == [$codex, \"resume\", $sid])"
        + " | .id] | unique | if length == 1 then .[0] else error("
        + "\"expected one live Codex pane\") end' > /tmp/codex-window-id"
    )
    workstation.succeed(
        "su jonathan -c 'wid=$(cat /tmp/codex-window-id); "
        "printf \"%s\\tcodex\\t%s\\t/etc\\t%s\\n\" \"$wid\" "
        f"\"{codex_sid}\" \"$(date +%s)\" > "
        "/home/jonathan/.cache/kitty-session/pane-sessions.tsv'"
    )
    codex_window_id = int(workstation.succeed(
        "cat /tmp/codex-window-id"
    ).strip())

    # --- Phase 2: save. Files must materialize and parse cleanly. ---
    workstation.succeed("su jonathan -c kitty-session-save")
    workstation.succeed("test -s /home/jonathan/.cache/kitty-session/snapshot.json")
    workstation.succeed("test -s /home/jonathan/.cache/kitty-session/last.session")
    workstation.succeed(
        "jq -e --arg sid '" + codex_sid + "' '"
        ".[0].tabs[].windows[] "
        f"| select(.id == {codex_window_id}) "
        "| .codex_session_id == $sid "
        "and (has(\"claude_session_id\") | not)' "
        "/home/jonathan/.cache/kitty-session/snapshot.json"
    )
    print(
        "[diag] saved session:\n"
        + workstation.succeed("cat /home/jonathan/.cache/kitty-session/last.session")
    )
    # Every session-file line must start with a known directive; kitty aborts
    # loading on one it does not know (such as `new_window`).
    workstation.succeed(
        "awk 'NF && !/^(new_os_window|new_tab|launch|cd|layout|focus|"
        "enabled_layouts|tab_title|os_window_class|os_window_name|"
        "os_window_state|os_window_size)( |$)/ {print; bad=1} "
        "END {exit bad}' /home/jonathan/.cache/kitty-session/last.session"
    )
    # 4 launch directives — one per pane.
    workstation.succeed(
        "test $(grep -c '^launch' "
        "/home/jonathan/.cache/kitty-session/last.session) -eq 4"
    )
    # Each magic sleep arg must appear in the session file (proves the
    # convert script preserves the foreground command, not just titles).
    for _, magic in panes:
        workstation.succeed(
            f"grep -q 'sleep {magic}' "
            "/home/jonathan/.cache/kitty-session/last.session"
        )

    # --- Phase 3: kill kitty: close-os-window first, then SIGKILL stragglers. ---
    print("[diag] ps before kill:\n" + workstation.succeed(
        "ps -u jonathan -o pid,comm,args --no-headers || true"
    ))
    workstation.succeed(
        f"su jonathan -c '{sock_cmd} close-os-window --match=all || true'"
    )
    workstation.sleep(2)
    # `kit` matches `.kitty-wrapped` (wrapProgram prefixes the binary with
    # `.`) and `kitten`.
    workstation.succeed(
        "for _ in 1 2 3 4 5; do "
        "  pids=$(ps -u jonathan -o pid,comm --no-headers | "
        "    awk '$2 ~ /kit/ {print $1}'); "
        "  [ -z \"$pids\" ] && break; "
        "  echo $pids | xargs kill -KILL 2>/dev/null || true; "
        "  sleep 1; "
        "done; true"
    )
    print("[diag] ps after kill:\n" + workstation.succeed(
        "ps -u jonathan -o pid,comm,args --no-headers || true"
    ))
    workstation.succeed("rm -f /tmp/kitty.sock-*")

    # --- Phase 4: relaunch via wrapper — must auto-inject --session.
    # Use shell backgrounding (& + setsid) instead of kitty's --detach,
    # which can spawn an extra default OS window alongside the session. ---
    workstation.succeed(
        "su jonathan -c 'DISPLAY=:0 setsid kitty </dev/null "
        ">/tmp/kitty-relaunch.log 2>&1 &'"
    )
    # Diagnostics before the wait: a timeout there leaves nothing to inspect.
    workstation.sleep(3)
    print("[diag pre-wait] restore.log:\n" + workstation.succeed(
        "cat /tmp/kitty-restore.log 2>&1 || true"
    ))
    print("[diag pre-wait] sockets:\n" + workstation.succeed(
        "find /tmp -maxdepth 1 -name 'kitty.sock-*' 2>&1 || true"
    ))
    workstation.wait_until_succeeds(
        f"su jonathan -c '{sock_cmd} ls >/dev/null'", timeout=30
    )

    # --- Phase 5: capture the restored state and assert the topology. ---
    workstation.wait_until_succeeds(
        f"su jonathan -c '{sock_cmd} ls > /tmp/ls-after.json'", timeout=20
    )
    # Give kitty a moment to finish spawning all session-restored windows.
    workstation.sleep(3)
    workstation.succeed(f"su jonathan -c '{sock_cmd} ls > /tmp/ls-after.json'")
    print("[diag] kitty-wrapper.log:\n" + workstation.succeed(
        "cat /tmp/kitty-wrapper.log 2>&1 || true"
    ))
    print("[diag] kitty-restore.log:\n" + workstation.succeed(
        "cat /tmp/kitty-restore.log 2>&1 || true"
    ))
    print("[diag] kitty-relaunch.log:\n" + workstation.succeed(
        "cat /tmp/kitty-relaunch.log 2>&1 || true"
    ))
    print("[diag] ls-after.json:\n" + workstation.succeed("cat /tmp/ls-after.json"))

    # Wait for restore-session to finish injecting all panes (async).
    workstation.wait_until_succeeds(
        f"su jonathan -c '{sock_cmd} ls > /tmp/ls-after.json' && "
        "jq -e '[.[].tabs[].windows[]] | length == 4' /tmp/ls-after.json",
        timeout=30,
    )
    # Successful completion is stricter than terminal settlement: the guard
    # may disappear only after the exact intended Codex argv is foreground.
    restore_guard = (
        "/home/jonathan/.local/state/claude/kitty-restore/restore-incomplete"
    )
    workstation.wait_until_succeeds(
        f"su jonathan -c '{sock_cmd} ls > /tmp/ls-after.json' && "
        "jq -e --arg codex '"
        + codex_bin
        + "' --arg sid '"
        + codex_sid
        + "' '[.[].tabs[].windows[].foreground_processes[]?.cmdline] "
        "| any(. == [$codex, \"resume\", $sid])' /tmp/ls-after.json",
        timeout=30,
    )
    workstation.wait_until_succeeds(f"test ! -e {restore_guard}", timeout=30)

    # A subsequent real save must keep the exact restored thread identity.
    # This is the no-hook regression: process argv alone cannot safely invent
    # which same-cwd Codex thread the pane owns.
    workstation.succeed("su jonathan -c kitty-session-save")
    workstation.succeed(
        "jq -e --arg sid '"
        + codex_sid
        + "' '[.[].tabs[].windows[].codex_session_id?] | any(. == $sid)' "
        "/home/jonathan/.cache/kitty-session/snapshot.json"
    )
    print("[diag] ls-after final:\n" + workstation.succeed("cat /tmp/ls-after.json"))

    # Both ordinary commands must be back, with their cwds. The Codex pane's
    # exact foreground command was asserted above before guard removal.
    for cwd, magic in panes:
        workstation.succeed(
            f"jq -e '[.[].tabs[].windows[].cwd] | any(. == \"{cwd}\")' "
            "/tmp/ls-after.json"
        )
        workstation.succeed(
            "jq -e '[.[].tabs[].windows[].foreground_processes[]?.cmdline | "
            f"join(\" \")] | any(. | endswith(\"sleep {magic}\"))' "
            "/tmp/ls-after.json"
        )

    # 2x2 grid. `groups | length == 4` passes for four panes in one column too.
    # `kitty @ ls` has no pixel geometry, but `layout_state.pairs` is the exact
    # split tree; `shp` erases the leaf ids, which kitty reallocates, and keeps
    # the structure. `horizontal` is serialized only when false, hence has()
    # rather than `// true`, which jq would also apply to an explicit false.
    shp = (
        'def shp: if . == null then null '
        'elif type == "object" then '
        '[(if has("horizontal") then .horizontal else true end), '
        '(.one|shp), (.two|shp)] else "pane" end; '
    )
    # Two side-by-side columns, each split top/bottom.
    grid_2x2 = '[true,[false,"pane","pane"],[false,"pane","pane"]]'
    # Two panes side by side — the canonical form for a remainder of 2.
    grid_1x2 = '[true,"pane","pane"]'
    workstation.succeed(
        "jq -e '.[0].tabs[0].layout == \"splits\"' /tmp/ls-after.json"
    )
    workstation.succeed(
        "jq -e '.[0].tabs[0].groups | length == 4' /tmp/ls-after.json"
    )
    workstation.succeed(
        f"jq -e '{shp}.[0].tabs[0].layout_state.pairs | shp == {grid_2x2}' "
        "/tmp/ls-after.json"
    )

    # --- Phase 5b: what a later snapshot can record for pane 0.
    # `window.cmdline` is the live /proc/<pid>/cmdline, falling back to the argv
    # kitty spawned once that process is gone (the zombie case: claude gone, an
    # orphaned stdio MCP server holding the pty). Pane 0 is spawned through
    # `kitty-restore-session --exec-pane0 <argv...>`, so the stub decides that
    # fallback. tests/kitty-scripts.nix phase J covers the dead-process half.
    stub = "/home/jonathan/.cache/kitty-session/stub-session"
    stub_line = workstation.succeed(f"cat {stub}").strip()
    print("[diag] stub:\n" + stub_line)
    # kitty session-parses the line with shlex (kitty/session.py), so
    # shlex is also how the argv it hands pane 0 is read back out.
    stub_toks = shlex.split(stub_line)
    assert "--exec-pane0" in stub_toks, (
        "the stub does not launch pane 0 through --exec-pane0:\n" + stub_line
    )
    pane0_argv = stub_toks[stub_toks.index("--exec-pane0") + 1:]
    assert pane0_argv, (
        "the stub named NO argv after --exec-pane0. That is the shape "
        "whose recorded cmdline pointed back at the launcher, and pane 0 "
        "opens a bare shell instead of its own command:\n" + stub_line
    )
    cmdlines = json.loads(workstation.succeed(
        "jq -c '[.[].tabs[].windows[].cmdline]' /tmp/ls-after.json"
    ))
    print("[diag] pane-0 argv: " + json.dumps(pane0_argv))
    print("[diag] live cmdlines: " + json.dumps(cmdlines))
    # execvp keeps the pid, so no live cmdline ever holds --exec-pane0 and a
    # check for the flag passes vacuously. Assert the positive instead: pane 0
    # runs the argv the stub named. That fails if --exec-pane0 refused (the
    # window shows $SHELL), never exec'd, or truncated the argv.
    assert pane0_argv in cmdlines, (
        "no window is running pane 0's recorded command "
        f"{pane0_argv}; live cmdlines are {cmdlines}. --exec-pane0 either "
        "refused and opened a shell, or never exec'd at all."
    )
    assert not [c for c in cmdlines if len(c) > 1 and c[1] == "--exec-pane0"], (
        f"a window is still running the pane-0 launcher: {cmdlines}. The "
        "next snapshot would record that as pane 0's command, and the "
        "restore after it would exec the launcher again."
    )

    # === Phase 6: kitty-panes-reflow ===
    # Every pane may be a long-lived `claude`, so reflow must re-parent, never
    # respawn: each assertion compares PIDs, not only topology. An already
    # canonical layout must be left alone.

    def reflow_state(path):
        """(group ids per tab, focused window, window->pid) from ls.

        `window.pid` is the process kitty forked for the window, so it survives a
        re-parent but not a respawn. `foreground_processes` cannot tell: it can be
        empty between two calls while the pane is alive.
        """
        workstation.succeed(f"su jonathan -c '{sock_cmd} ls > {path}'")
        groups = workstation.succeed(
            f"jq -cS '[.[].tabs[] | {{tab: .id, g: [.groups[].id]}}]' {path}"
        ).strip()
        focus = workstation.succeed(
            "jq -cS '[.[].tabs[] | select(.is_focused) | .windows[] | "
            f"select(.is_focused) | .id]' {path}"
        ).strip()
        pids = workstation.succeed(
            "jq -cS '[.[].tabs[].windows[] | {id: .id, pid: .pid}] "
            f"| sort_by(.id)' {path}"
        ).strip()
        return groups, focus, pids

    # --- 6a: an already-canonical layout is left alone. kitty reallocates group
    # ids on every attach, so an unchanged set proves no detach happened.
    before = reflow_state("/tmp/reflow-noop-before.json")
    print("[diag] reflow no-op before: " + repr(before))
    workstation.succeed("su jonathan -c kitty-panes-reflow")
    workstation.sleep(1)
    after = reflow_state("/tmp/reflow-noop-after.json")
    print("[diag] reflow no-op after:  " + repr(after))
    assert before == after, (
        "reflow churned an already-canonical layout.\n"
        f"before: {before}\nafter:  {after}\n"
        "Group ids move only when a window is detached; focus moves "
        "because every detach makes its target tab active. Either "
        "changing here means running this on a hunch would tear up a "
        "screenful of live claude sessions."
    )

    # --- 6b: a tab in `stack` layout. It serializes no `pairs` at all,
    # so it can never be canonical; reflow has to switch it to splits
    # and rebuild — without restarting any of the four processes.
    workstation.succeed(f"su jonathan -c '{sock_cmd} goto-layout stack'")
    workstation.sleep(1)
    workstation.succeed(
        f"su jonathan -c '{sock_cmd} ls > /tmp/reflow-stack-before.json'"
    )
    workstation.succeed(
        "jq -e '.[0].tabs[0].layout == \"stack\"' "
        "/tmp/reflow-stack-before.json"
    )
    _, _, pids_before = reflow_state("/tmp/reflow-stack-before.json")
    workstation.succeed("su jonathan -c kitty-panes-reflow")
    workstation.sleep(2)
    workstation.succeed(
        f"su jonathan -c '{sock_cmd} ls > /tmp/reflow-stack-after.json'"
    )
    print("[diag] after stack reflow:\n" + workstation.succeed(
        "cat /tmp/reflow-stack-after.json"
    ))
    workstation.succeed(
        "jq -e '.[0].tabs | length == 1' /tmp/reflow-stack-after.json"
    )
    workstation.succeed(
        "jq -e '.[0].tabs[0].layout == \"splits\"' "
        "/tmp/reflow-stack-after.json"
    )
    workstation.succeed(
        f"jq -e '{shp}.[0].tabs[0].layout_state.pairs | shp == {grid_2x2}' "
        "/tmp/reflow-stack-after.json"
    )
    _, _, pids_after = reflow_state("/tmp/reflow-stack-after2.json")
    assert pids_before == pids_after, (
        "reflow did not preserve the pane processes.\n"
        f"before: {pids_before}\nafter:  {pids_after}\n"
        "Every step must be a `detach-window` re-parent; a `launch` "
        "anywhere in the sequence kills the user's claude session and "
        "starts a new one."
    )

    # --- 6c: more panes than fit one tab. Six in a single tab spill to
    # a second tab holding the canonical form for the remainder (2),
    # again with every process intact.
    for magic in ("44444", "55555"):
        workstation.succeed(
            f"su jonathan -c '{sock_cmd} launch --location=hsplit "
            f"--keep-focus {sleep_bin} {magic}'"
        )
    workstation.sleep(2)
    workstation.succeed(
        f"su jonathan -c '{sock_cmd} ls > /tmp/reflow-six-before.json'"
    )
    workstation.succeed(
        "jq -e '[.[].tabs[].windows[]] | length == 6' "
        "/tmp/reflow-six-before.json"
    )
    workstation.succeed(
        "jq -e '.[0].tabs | length == 1' /tmp/reflow-six-before.json"
    )
    _, focus_before, six_pids_before = reflow_state(
        "/tmp/reflow-six-before.json"
    )
    workstation.succeed("su jonathan -c kitty-panes-reflow")
    workstation.sleep(2)
    workstation.succeed(
        f"su jonathan -c '{sock_cmd} ls > /tmp/reflow-six-after.json'"
    )
    print("[diag] after six-pane reflow:\n" + workstation.succeed(
        "cat /tmp/reflow-six-after.json"
    ))
    workstation.succeed(
        "jq -e '.[0].tabs | length == 2' /tmp/reflow-six-after.json"
    )
    workstation.succeed(
        f"jq -e '{shp}.[0].tabs[0].layout_state.pairs | shp == {grid_2x2}' "
        "/tmp/reflow-six-after.json"
    )
    workstation.succeed(
        f"jq -e '{shp}.[0].tabs[1].layout_state.pairs | shp == {grid_1x2}' "
        "/tmp/reflow-six-after.json"
    )
    _, focus_after, six_pids_after = reflow_state(
        "/tmp/reflow-six-after2.json"
    )
    assert six_pids_before == six_pids_after, (
        "a six-pane reflow lost or restarted a pane process.\n"
        f"before: {six_pids_before}\nafter:  {six_pids_after}"
    )
    assert focus_before == focus_after, (
        "reflow left the cursor somewhere the user did not put it.\n"
        f"before: {focus_before}\nafter:  {focus_after}\n"
        "Every detach ends with target_tab.make_active(), so the "
        "originally-focused window has to be re-focused at the end."
    )

    # --- 6d: the rebuilt two-tab layout is itself canonical, so a second run
    # does nothing; otherwise reflow would churn on every invocation.
    settled_before = reflow_state("/tmp/reflow-settle-before.json")
    workstation.succeed("su jonathan -c kitty-panes-reflow")
    workstation.sleep(1)
    settled_after = reflow_state("/tmp/reflow-settle-after.json")
    assert settled_before == settled_after, (
        "reflow does not recognise its own output as canonical.\n"
        f"before: {settled_before}\nafter:  {settled_after}"
    )

    # --- 6e: a refusal must reach the user. The ctrl+shift+r binding runs
    # reflow with "launch --type=background", whose output goes to kitty's log,
    # not a window. Driven the same way, with the reflow lock held.
    workstation.succeed(
        "su jonathan -c 'flock -x /home/jonathan/.cache/kitty-session/"
        "reflow.lock sleep 30 >/dev/null 2>&1 &'"
    )
    workstation.sleep(2)
    workstation.succeed(
        f"su jonathan -c '{sock_cmd} launch --type=background -- "
        "/etc/profiles/per-user/jonathan/bin/kitty-panes-reflow'"
    )
    workstation.sleep(3)
    workstation.succeed(f"su jonathan -c '{sock_cmd} ls > /tmp/reflow-notice.json'")
    print("[diag] with the notice up:\n" + workstation.succeed(
        "jq -c '[.[].tabs[] | {g: [.groups[] | {id, windows}], "
        "w: [.windows[] | {id, title, ui: .env.KITTY_SESSION_UI}]}]' "
        "/tmp/reflow-notice.json"
    ))
    workstation.succeed(
        "jq -e '[.[].tabs[].windows[] | "
        'select(.title == "kitty-panes-reflow")] | length == 1\' '
        "/tmp/reflow-notice.json"
    )
    # Marked as this module's own chrome, so a snapshot taken while it
    # is up does not restore it as a pane.
    workstation.succeed(
        "jq -e '[.[].tabs[].windows[] | "
        'select(.title == "kitty-panes-reflow") | '
        ".env.KITTY_SESSION_UI] == [\"1\"]' /tmp/reflow-notice.json"
    )
    notice_text = workstation.succeed(
        f"su jonathan -c '{sock_cmd} get-text "
        "--match title:kitty-panes-reflow'"
    )
    print("[diag] notice text:\n" + notice_text)
    assert "another reflow is already running" in notice_text, (
        "the notice overlay does not carry the refusal, so the user is "
        "left with an unexplained non-event.\n" + notice_text
    )
    assert "press Enter to dismiss" in notice_text, (
        "the notice does not say how to get rid of it."
    )

    # It takes no grid slot: it is an overlay in its base window's group and
    # window_is_internal() filters it, so reflow sees the layout as canonical.
    # Wait the lock holder out instead of killing it: `flock` keeps the fd open
    # in the child it execs, and `pkill -f` would match the driver's own shell.
    workstation.wait_until_succeeds(
        "flock -n -x /home/jonathan/.cache/kitty-session/reflow.lock "
        "true",
        timeout=60,
    )
    workstation.sleep(1)
    notice_before = reflow_state("/tmp/reflow-notice-before.json")
    workstation.succeed("su jonathan -c kitty-panes-reflow")
    workstation.sleep(1)
    notice_after = reflow_state("/tmp/reflow-notice-after.json")
    assert notice_before == notice_after, (
        "a reflow notice window was counted as a pane, so reflow tore "
        "up a canonical layout to make room for kitty chrome.\n"
        f"before: {notice_before}\nafter:  {notice_after}"
    )
  '';
}
