set -euo pipefail
export PATH="$PWD/fakebin:$PATH"
mkdir -p fakebin fx state

# Fake claude records its argv, one argument per record.
cat > fakebin/claude <<'STUB'
#!/bin/sh
: > "$ARGV_OUT"
for a in "$@"; do
  printf '%s\n===ARG===\n' "$a" >> "$ARGV_OUT"
done
exit 0
STUB
chmod +x fakebin/claude

SID=$(python3 @mkFixtures@ "$PWD/fx" "$PWD/fakebin")
export HOME="$PWD/fx/home"
export XDG_CACHE_HOME="$HOME/.cache"
export XDG_STATE_HOME="$PWD/fx/state-home"
# Not the real /tmp/kitty-stub-session: that belongs to the user's live kitty.
export KITTY_STUB_PATH="$PWD/state/stub-session"

# --- Phase A: the stub is exactly one line, notice or no notice ---
kitty-restore-session --emit-stub
[ -s "$KITTY_STUB_PATH" ] || {
  echo "FAIL(A): --emit-stub wrote no stub at all"; exit 1; }
echo "--- stub ---"; cat "$KITTY_STUB_PATH"; echo "--- end stub ---"
stub_lines=$(wc -l < "$KITTY_STUB_PATH")
[ "$stub_lines" -eq 1 ] || {
  echo "FAIL(A): stub is $stub_lines lines, not 1. A kitty session"
  echo "  file is line-oriented; every extra line is a directive"
  echo "  kitty mis-parses into an error overlay window."
  exit 1; }
grep -q '^launch ' "$KITTY_STUB_PATH" || {
  echo "FAIL(A): stub's single line is not a launch directive"; exit 1; }

# Resume argv is canonical and carries no auto-submitted recovery prompt.
kitty-restore-session --dump-panes > state/panes.json
if jq -e '.[].cmd[]? | select(test("restored by kitty"))' \
    state/panes.json > /dev/null; then
  cat state/panes.json
  echo "FAIL(A): restore still submits its recovery notice as argv"
  exit 1
fi
jq -e --arg sid "$SID" \
  '.[0].cmd == [($ENV.PWD + "/fakebin/claude"), "--resume", $sid]' \
  state/panes.json > /dev/null || {
  cat state/panes.json
  echo "FAIL(A): pane 0 is not the canonical claude --resume UUID argv"
  exit 1; }

restore_root="$XDG_STATE_HOME/claude/kitty-restore"
note="$restore_root/$(cat "$restore_root/current")/pane-1.md"
[ -f "$note" ] || {
  echo "FAIL(A): --emit-stub wrote no private recovery note at $note"
  exit 1; }
[ -f "$note.pending" ] || {
  echo "FAIL(A): the one-shot pickup marker is missing"
  exit 1; }
[ "$(stat -c %a "$(dirname "$note")")" = 700 ] || {
  echo "FAIL(A): recovery-note directory is not mode 700"; exit 1; }
[ "$(stat -c %a "$note")" = 600 ] || {
  echo "FAIL(A): recovery note is not mode 600"; exit 1; }
grep -qF "This pane was restored by kitty" "$note" || {
  echo "FAIL(A): recovery note omits the restore boundary"; exit 1; }
grep -qF "edited 6 file(s):" "$note" || {
  echo "FAIL(A): recovery note lost the orphan edit details"; exit 1; }
grep -qF -- "--env KITTY_RESTORE_NOTE=$note" "$KITTY_STUB_PATH" || {
  cat "$KITTY_STUB_PATH"
  echo "FAIL(A): pane 0 launch does not carry KITTY_RESTORE_NOTE"
  exit 1; }

# Codex recovery notes always name the recorded cwd: Git repositories get a
# bounded dirty/staged summary, non-Git directories say no status exists.
codex_sid=66666666-aaaa-4666-8666-666666666666
codex_note_case() { # <label> <cwd>
  local label="$1" case_cwd="$2"
  local case_cache="$PWD/fx/codex-$label-cache"
  local case_state="$PWD/fx/codex-$label-state"
  mkdir -p "$case_cache/kitty-session"
  jq -n --arg cwd "$case_cwd" --arg sid "$codex_sid" '
    [{tabs: [{windows: [{
      id: 1, cwd: $cwd, title: "codex",
      cmdline: ["/bin/zsh"], codex_session_id: $sid,
      foreground_processes: [{cmdline: ["/usr/bin/codex"]}]
    }]}]}]
  ' > "$case_cache/kitty-session/snapshot.json"
  (
    export XDG_CACHE_HOME="$case_cache"
    export XDG_STATE_HOME="$case_state"
    export KITTY_STUB_PATH="$PWD/state/stub-codex-$label"
    kitty-restore-session --emit-stub
  )
  local case_root="$case_state/claude/kitty-restore"
  printf '%s/%s/pane-1.md\n' "$case_root" "$(cat "$case_root/current")"
}

codex_git_cwd="$PWD/fx/codex-git-work"
mkdir -p "$codex_git_cwd"
git init -q "$codex_git_cwd"
printf 'base\n' > "$codex_git_cwd/tracked"
git -C "$codex_git_cwd" add tracked
git -C "$codex_git_cwd" -c user.name=Fixture \
  -c user.email=fixture@example.invalid commit -qm base
printf 'dirty\n' >> "$codex_git_cwd/tracked"
printf 'staged\n' > "$codex_git_cwd/staged"
git -C "$codex_git_cwd" add staged
codex_git_note=$(codex_note_case git "$codex_git_cwd")
grep -qF "Working directory: $codex_git_cwd." "$codex_git_note" || {
  cat "$codex_git_note"
  echo "FAIL(A/Codex): Git note omitted the recorded cwd"; exit 1; }
grep -qF 'Git working tree: 2 changed file(s), 1 staged.' \
  "$codex_git_note" || {
  cat "$codex_git_note"
  echo "FAIL(A/Codex): Git note omitted the dirty/staged summary"; exit 1; }

codex_non_git_cwd="$PWD/fx/codex-non-git-work"
mkdir -p "$codex_non_git_cwd"
codex_non_git_note=$(codex_note_case non-git "$codex_non_git_cwd")
grep -qF "Working directory: $codex_non_git_cwd." \
  "$codex_non_git_note" || {
  cat "$codex_non_git_note"
  echo "FAIL(A/Codex): non-Git note omitted the recorded cwd"; exit 1; }
grep -qF 'Git status unavailable (not a Git working tree or status probe failed).' \
  "$codex_non_git_note" || {
  cat "$codex_non_git_note"
  echo "FAIL(A/Codex): non-Git note did not explain missing status"; exit 1; }

# --- Phase A2: the sanitiser's alphabet is kitty's, not wc's ---
# kitty splits a session file with str.splitlines(), which breaks on more
# code points than the U+000A `wc -l` counts; the list comes from CPython.
mkdir -p breaks
python3 @mkBreakFixtures@ "$PWD/breaks" > state/break-labels
echo "str.splitlines() breaks on:" \
  "$(tr '\n' ' ' < state/break-labels)"
[ "$(wc -l < state/break-labels)" -ge 2 ] || {
  echo "FAIL(A2): the line-break alphabet came back empty; every"
  echo "  assertion below would pass vacuously."
  exit 1; }
while read -r label; do
  (
    export XDG_CACHE_HOME="$PWD/breaks/$label"
    export XDG_STATE_HOME="$PWD/breaks/$label-state"
    export KITTY_STUB_PATH="$PWD/state/stub-$label"
    kitty-restore-session --emit-stub
  ) || {
    echo "FAIL(A2/$label): --emit-stub failed outright"; exit 1; }
  python3 @mkLineCheck@ "$PWD/state/stub-$label" 1 || {
    echo "FAIL(A2/$label): a $label in the pane's cwd/title survived"
    echo "  into the --session stub, so kitty parses one launch"
    echo "  directive as several and answers with an error overlay"
    echo "  instead of the user's pane."
    exit 1; }
  # last.session is a session file too, and convert quotes the same
  # values plus the pane's argv.
  kitty-session-convert \
    < "$PWD/breaks/$label/kitty-session/snapshot.json" \
    > "$PWD/state/conv-$label.session"
  python3 @mkLineCheck@ "$PWD/state/conv-$label.session" 2 || {
    echo "FAIL(A2/$label): last.session renders one pane as more"
    echo "  than a layout plus a launch — kitty refuses the file"
    echo "  with 'The startup session was invalid'."
    exit 1; }
done < state/break-labels

# --- Phase B: pane 0 receives no prompt argv; hook types one draft ---
# Driven through the stub, not a direct --exec-pane0 call: the launch line's
# argv is half of what pane 0 becomes (phase J).
export ARGV_OUT="$PWD/state/pane0-argv"
python3 @mkStubExec@ "$KITTY_STUB_PATH" 2> state/pane0-stderr
echo "--- pane0 stderr ---"; cat state/pane0-stderr
[ -s "$ARGV_OUT" ] || {
  echo "FAIL(B): pane 0's command never ran / recorded no argv"; exit 1; }
echo "--- pane0 argv ---"; cat "$ARGV_OUT"; echo "--- end argv ---"
grep -qxF -- "--resume" "$ARGV_OUT" || {
  echo "FAIL(B): pane 0 did not resume the recorded session"; exit 1; }
grep -qxF -- "$SID" "$ARGV_OUT" || {
  echo "FAIL(B): pane 0 resumed the wrong session id"; exit 1; }
[ "$(grep -cxF '===ARG===' "$ARGV_OUT")" -eq 2 ] || {
  cat "$ARGV_OUT"
  echo "FAIL(B): pane 0 received extra argv beyond --resume and UUID"
  exit 1; }
if grep -qF "restored by kitty" "$ARGV_OUT"; then
  echo "FAIL(B): recovery context was still submitted as prompt argv"
  exit 1
fi

# The shared SessionStart recorder confirms this numeric window exists
# on this socket before claiming the marker. send-text stdin must be the
# exact constant draft bytes, without CR/LF, and the marker is one-shot.
printf '[{"tabs":[{"windows":[{"id":77}]}]}]\n' \
  > state/draft-ls.json
printf '{"session_id":"%s","cwd":"%s"}\n' "$SID" "$PWD/fx/work" \
  > state/draft-hook.json
export DRAFT_LS_JSON="$PWD/state/draft-ls.json"
export DRAFT_BYTES="$PWD/state/draft-bytes"
export DRAFT_CALLS="$PWD/state/draft-calls"
export CLAUDE_CODE_ENTRYPOINT=cli
: > "$DRAFT_CALLS"
draft_rc() {
  if [ "$4" = ls ]; then cat "$DRAFT_LS_JSON"; return 0; fi
  if [ "$4" = send-text ]; then
    printf 'send-text\n' >> "$DRAFT_CALLS"
    cat > "$DRAFT_BYTES"
    return 0
  fi
  return 2
}
kitty() { draft_rc "$@"; }
kitten() { draft_rc "$@"; }
export -f draft_rc kitty kitten

KITTY_WINDOW_ID=77 KITTY_LISTEN_ON=unix:/fixture \
  KITTY_RESTORE_NOTE="$note" \
  claude-kitty-pane-record < state/draft-hook.json
python3 -c 'from pathlib import Path; assert Path("state/draft-bytes").read_bytes() == b"Read $KITTY_RESTORE_NOTE."'
[ -f "$note.uncertain" ] && [ ! -e "$note.pending" ] \
  && [ ! -e "$note.sending" ] || {
  echo "FAIL(B): attempted delivery did not end in honest .uncertain"
  exit 1
}
[ "$(wc -l < "$DRAFT_CALLS")" -eq 1 ] || {
  echo "FAIL(B): expected exactly one send-text call"; exit 1; }

# Second SessionStart sees only terminal .uncertain and cannot type twice.
KITTY_WINDOW_ID=77 KITTY_LISTEN_ON=unix:/fixture \
  KITTY_RESTORE_NOTE="$note" \
  claude-kitty-pane-record < state/draft-hook.json
[ "$(wc -l < "$DRAFT_CALLS")" -eq 1 ] || {
  echo "FAIL(B): one-shot pickup was sent more than once"; exit 1; }

# A handled failure before send-text is spawned can prove no external
# boundary was crossed, so it is the sole path allowed to restore pending.
kitty-restore-session --emit-stub
note="$restore_root/$(cat "$restore_root/current")/pane-1.md"
before_calls=$(wc -l < "$DRAFT_CALLS")
KITTY_RESTORE_TEST=1 KITTY_RESTORE_TEST_FAIL_BEFORE_SEND=1 \
  KITTY_WINDOW_ID=77 KITTY_LISTEN_ON=unix:/fixture \
  KITTY_RESTORE_NOTE="$note" \
  claude-kitty-pane-record < state/draft-hook.json
[ -f "$note.pending" ] && [ ! -e "$note.sending" ] \
  && [ ! -e "$note.uncertain" ] || {
  echo "FAIL(B): handled pre-spawn failure did not restore .pending"
  exit 1
}
[ "$(wc -l < "$DRAFT_CALLS")" -eq "$before_calls" ] || {
  echo "FAIL(B): pre-spawn failure still invoked send-text"; exit 1; }

# A crash-sized interruption after invocation leaves .sending. The next
# cold-start reconciliation must convert it to .uncertain, never pending,
# so automatic recovery cannot duplicate possibly delivered input.
old_note="$note"
KITTY_RESTORE_TEST=1 KITTY_RESTORE_TEST_LEAVE_SENDING_AFTER_SEND=1 \
  KITTY_WINDOW_ID=77 KITTY_LISTEN_ON=unix:/fixture \
  KITTY_RESTORE_NOTE="$old_note" \
  claude-kitty-pane-record < state/draft-hook.json
[ -f "$old_note.sending" ] && [ ! -e "$old_note.pending" ] || {
  echo "FAIL(B): post-send interruption did not retain .sending"
  exit 1
}
[ "$(wc -l < "$DRAFT_CALLS")" -eq "$((before_calls + 1))" ] || {
  echo "FAIL(B): post-send seam did not cross exactly one send boundary"
  exit 1
}
kitty-restore-session --emit-stub
[ -f "$old_note.uncertain" ] && [ ! -e "$old_note.sending" ] \
  && [ ! -e "$old_note.pending" ] || {
  echo "FAIL(B): stale .sending was not reconciled to .uncertain"
  exit 1
}
KITTY_WINDOW_ID=77 KITTY_LISTEN_ON=unix:/fixture \
  KITTY_RESTORE_NOTE="$old_note" \
  claude-kitty-pane-record < state/draft-hook.json
[ "$(wc -l < "$DRAFT_CALLS")" -eq "$((before_calls + 1))" ] || {
  echo "FAIL(B): reconciled .uncertain was automatically resent"
  exit 1
}

# Re-arm through the real writer, then make preflight omit this window.
# send-text itself always exits zero, so target absence must leave the
# marker pending and produce no fallback bytes.
kitty-restore-session --emit-stub
note="$restore_root/$(cat "$restore_root/current")/pane-1.md"
printf '[{"tabs":[{"windows":[{"id":88}]}]}]\n' \
  > state/draft-ls-miss.json
export DRAFT_LS_JSON="$PWD/state/draft-ls-miss.json"
before_bytes=$(sha256sum "$DRAFT_BYTES" | cut -d' ' -f1)
before_miss_calls=$(wc -l < "$DRAFT_CALLS")
KITTY_WINDOW_ID=77 KITTY_LISTEN_ON=unix:/fixture \
  KITTY_RESTORE_NOTE="$note" \
  claude-kitty-pane-record < state/draft-hook.json \
  2> state/draft-miss.err
after_bytes=$(sha256sum "$DRAFT_BYTES" | cut -d' ' -f1)
[ "$before_bytes" = "$after_bytes" ] || {
  echo "FAIL(B): target-miss preflight still sent terminal bytes"
  exit 1; }
[ "$(wc -l < "$DRAFT_CALLS")" -eq "$before_miss_calls" ] || {
  echo "FAIL(B): send-text ran despite target-miss preflight"; exit 1; }
[ -f "$note.pending" ] || {
  echo "FAIL(B): target-miss preflight consumed the pending marker"
  exit 1; }
grep -qi 'window' state/draft-miss.err || {
  echo "FAIL(B): target-miss preflight logged no diagnostic"; exit 1; }
unset -f draft_rc kitty kitten

# Atomic note replacement uses unpredictable same-directory temporary
# files. Predictable old .tmp symlinks must neither block a restore nor
# be followed, and concurrent writers must leave one complete note.
atomic_state="$PWD/fx/atomic-state"
atomic_dir="$atomic_state/claude/kitty-restore"
mkdir -p "$atomic_dir"
printf 'canary\n' > state/note-canary
ln -s "$PWD/state/note-canary" "$atomic_dir/pane-1.md.tmp"
ln -s "$PWD/state/note-canary" "$atomic_dir/pane-1.md.pending.tmp"
(
  export XDG_STATE_HOME="$atomic_state"
  kitty-restore-session --emit-stub
) & atomic_one=$!
(
  export XDG_STATE_HOME="$atomic_state"
  kitty-restore-session --emit-stub
) & atomic_two=$!
wait "$atomic_one"
wait "$atomic_two"
atomic_note="$atomic_dir/$(cat "$atomic_dir/current")/pane-1.md"
[ -f "$atomic_note" ] || {
  echo "FAIL(B): concurrent note writers left no final note"; exit 1; }
[ ! -L "$atomic_note" ] || {
  echo "FAIL(B): final recovery note remained a planted symlink"; exit 1; }
[ "$(cat state/note-canary)" = canary ] || {
  echo "FAIL(B): note writer followed a predictable temp symlink"
  exit 1; }
cmp -s "$note" "$atomic_note" || {
  echo "FAIL(B): concurrent note writers left partial/mixed content"
  diff -u "$note" "$atomic_note" || true
  exit 1; }

# A leaf symlink of the legacy layout is unlinked without being followed;
# launch uses only the private generation.
leaf_state="$PWD/fx/leaf-symlink-state"
leaf_dir="$leaf_state/claude/kitty-restore"
mkdir -p "$leaf_dir"
ln -s "$PWD/state/note-canary" "$leaf_dir/pane-1.md"
(
  export XDG_STATE_HOME="$leaf_state"
  export KITTY_STUB_PATH="$PWD/state/stub-leaf-symlink"
  kitty-restore-session --emit-stub
)
[ ! -e "$leaf_dir/pane-1.md" ] || {
  echo "FAIL(B): legacy loose note symlink survived cleanup"
  exit 1; }
[ "$(cat state/note-canary)" = canary ] || {
  echo "FAIL(B): recovery writer followed an existing note symlink"
  exit 1; }
grep -q -- '--env KITTY_RESTORE_NOTE=.*/generation-' \
  state/stub-leaf-symlink || {
  cat state/stub-leaf-symlink
  echo "FAIL(B): cleaned legacy note did not use generation state"
  exit 1
}

marker_state="$PWD/fx/marker-symlink-state"
marker_dir="$marker_state/claude/kitty-restore"
mkdir -p "$marker_dir"
ln -s "$PWD/state/note-canary" "$marker_dir/pane-1.md.pending"
(
  export XDG_STATE_HOME="$marker_state"
  export KITTY_STUB_PATH="$PWD/state/stub-marker-symlink"
  kitty-restore-session --emit-stub
)
[ ! -e "$marker_dir/pane-1.md.pending" ] || {
  echo "FAIL(B): legacy loose marker symlink survived cleanup"
  exit 1; }
[ "$(cat state/note-canary)" = canary ] || {
  echo "FAIL(B): recovery writer followed an existing marker symlink"
  exit 1; }
grep -q -- '--env KITTY_RESTORE_NOTE=.*/generation-' \
  state/stub-marker-symlink || {
  cat state/stub-marker-symlink
  echo "FAIL(B): cleaned legacy marker did not use generation state"
  exit 1
}

# State directories are repaired to private mode. A symlink at the
# restore-directory boundary is refused without touching its target, and
# pane 0 degrades to a plain shell.
mode_state="$PWD/fx/mode-state"
mkdir -p "$mode_state/claude/kitty-restore"
chmod 755 "$mode_state/claude/kitty-restore"
(
  export XDG_STATE_HOME="$mode_state"
  export KITTY_STUB_PATH="$PWD/state/stub-mode"
  kitty-restore-session --emit-stub
)
[ "$(stat -c %a "$mode_state/claude/kitty-restore")" = 700 ] || {
  echo "FAIL(B): pre-existing recovery directory was not repaired to 700"
  exit 1; }

symlink_state="$PWD/fx/symlink-state"
mkdir -p "$symlink_state/claude" state/note-target
ln -s "$PWD/state/note-target" \
  "$symlink_state/claude/kitty-restore"
(
  export XDG_STATE_HOME="$symlink_state"
  export KITTY_STUB_PATH="$PWD/state/stub-symlink-state"
  kitty-restore-session --emit-stub
)
[ ! -e state/note-target/pane-1.md ] || {
  echo "FAIL(B): recovery writer followed a parent-directory symlink"
  exit 1; }
if grep -qE -- '--exec-pane0|KITTY_RESTORE_NOTE' \
     state/stub-symlink-state; then
  cat state/stub-symlink-state
  echo "FAIL(B): unsafe note directory still launched restored agent"
  exit 1
fi

# Kitty's session parser expands `$VARS` after tokenization, so a `$` or
# splitlines character in pane 0's state path cannot be represented. The
# note/draft injection fails closed; the stub still launches a plain shell.
dollar_state="$PWD/fx/\$UNSET-state"
(
  export XDG_STATE_HOME="$dollar_state"
  export KITTY_STUB_PATH="$PWD/state/stub-dollar-state"
  kitty-restore-session --emit-stub
)
grep -qx 'launch' state/stub-dollar-state || {
  cat state/stub-dollar-state
  echo "FAIL(B): dollar-bearing state path did not degrade to plain shell"
  exit 1; }
line_state=$(printf '%s\n%s' "$PWD/fx/line" state)
(
  export XDG_STATE_HOME="$line_state"
  export KITTY_STUB_PATH="$PWD/state/stub-line-state"
  kitty-restore-session --emit-stub
)
grep -qx 'launch' state/stub-line-state || {
  cat state/stub-line-state
  echo "FAIL(B): line-breaking state path did not degrade to plain shell"
  exit 1; }

# --- Phase C: grid dispatch counts real panes only ---
# kitty-pane-add picks its split from the window count of the active tab, so
# an `__show_error__` overlay counted as a pane stacks every later pane in
# one column. /tmp/kitty.sock-* belongs to the user's live kitty;
# KITTY_LISTEN_ON points kitty-pane-add at the fake instead.
mkdir -p grid
python3 @mkGridFixtures@ "$PWD/grid"
cat > fakebin/kitty <<'STUB'
#!/bin/sh
# argv is always: @ --to <sock> <subcommand> [args...]
if [ "$4" = "ls" ]; then
  if [ -n "${KITTY_LS_CALLS:-}" ]; then
    printf 'ls\n' >> "$KITTY_LS_CALLS"
  fi
  if [ -n "${LS_JSON_2:-}" ] && [ -f "${LS_SWITCHED:-/nonexistent}" ]; then
    cat "$LS_JSON_2"
  else
    cat "$LS_JSON"
  fi
  exit 0
fi
# With LS_SWITCHED armed, the first non-ls command models the user switching
# OS window: later `ls` calls report another one focused.
if [ -n "${LS_SWITCHED:-}" ]; then : > "$LS_SWITCHED"; fi
shift 3
printf '%s\n' "$*" >> "$KITTY_CMD_LOG"
if [ "${1:-}" = launch ] && [ -n "${KITTY_FAKE_WINDOW_ID:-}" ]; then
  printf '%s\n' "$KITTY_FAKE_WINDOW_ID"
fi
exit 0
STUB
chmod +x fakebin/kitty
export KITTY_LISTEN_ON="unix:/nonexistent-socket-handled-by-fake"

pane_add() { # <fixture-name>
  export LS_JSON="$PWD/grid/$1.json"
  export KITTY_CMD_LOG="$PWD/state/$1.log"
  : > "$KITTY_CMD_LOG"
  kitty-pane-add --cwd /tmp -- /bin/sh
  echo "--- kitty-pane-add($1) issued ---"
  cat "$KITTY_CMD_LOG"
}

# One real pane plus an internal overlay must dispatch as one pane: a plain
# vsplit, no focus-window hop.
for case in error-overlay ask-dialog hints-overlay \
            unicode-input-overlay command-palette-overlay \
            resize-window-overlay; do
  pane_add "$case"
  grep -q '^launch --location=vsplit' "$PWD/state/$case.log" || {
    echo "FAIL(C/$case): expected the 1-real-pane branch (vsplit);"
    echo "  a kitty-internal window was counted as a user pane and"
    echo "  shifted the 2x2 grid dispatch by a step."
    exit 1; }
  if grep -q 'focus-window' "$PWD/state/$case.log"; then
    echo "FAIL(C/$case): focused a sibling that does not exist"
    exit 1
  fi
done

# Controls: two genuine panes, one of them a public kitten the user ran,
# must still take the 2-pane branch.
for case in two-real user-kitten; do
  pane_add "$case"
  grep -q '^focus-window --match=id:1' "$PWD/state/$case.log" || {
    echo "FAIL(C/$case): 2-real-pane branch lost — over-filtering"
    echo "  real panes is the mirror-image bug."
    exit 1; }
  grep -q '^launch --location=hsplit' "$PWD/state/$case.log" || {
    echo "FAIL(C/$case): expected hsplit on the left column"
    exit 1; }
done

# And the same class of window must not reach a restored session:
# kitty-session-convert would otherwise write `launch kitten
# __show_error__ ...` into last.session and re-open the overlay.
kitty-session-convert < grid/error-overlay.json > state/error.session
echo "--- converted error-overlay ---"; cat state/error.session
if grep -q '__show_error__' state/error.session; then
  echo "FAIL(C/convert): an internal overlay window was written into"
  echo "  the session file; restoring it re-opens kitty's own error"
  echo "  window as if the user had asked for it."
  exit 1
fi
[ "$(grep -c '^launch' state/error.session)" -eq 1 ] || {
  echo "FAIL(C/convert): expected exactly one launch directive"
  exit 1; }

# last.session is a session file too, and a claude pane's live argv carries
# the restore notice kitty-pane-add gave it, so convert can emit the same
# multi-line directive.
kitty-session-convert < grid/multiline-cmd.json > state/multi.session
echo "--- converted multiline-cmd ---"; cat state/multi.session
[ "$(wc -l < state/multi.session)" -eq 2 ] || {
  echo "FAIL(C/convert): last.session has"
  echo "  $(wc -l < state/multi.session) lines for one layout + one"
  echo "  pane. A pane whose argv holds the restore notice renders"
  echo "  as a multi-line launch directive, i.e. a session file"
  echo "  kitty refuses with 'The startup session was invalid'."
  exit 1; }
[ "$(grep -c '^launch' state/multi.session)" -eq 1 ] || {
  echo "FAIL(C/convert): expected exactly one launch directive"
  exit 1; }

# last.session is executable on its own, so it too renders Codex as
# `codex resume <UUID>` and replays no prompt.
kitty-session-convert < grid/codex-with-id.json \
  > state/codex-with-id.session
grep -qxF \
  'launch --cwd /tmp --title w1 /usr/bin/codex resume cccc3333-cccc-4333-8333-cccccccccccc' \
  state/codex-with-id.session || {
  cat state/codex-with-id.session
  echo "FAIL(C/convert): last.session replayed Codex flags or a"
  echo "  positional prompt instead of the exact recorded UUID."
  exit 1; }
SHELL=/bin/sh kitty-session-convert < grid/codex-without-id.json \
  > state/codex-without-id.session
grep -qxF \
  'launch --cwd /tmp --title w1 /bin/sh' \
  state/codex-without-id.session || {
  cat state/codex-without-id.session
  echo "FAIL(C/convert): last.session replayed a Codex prompt without"
  echo "  an exact UUID instead of degrading to a clean user shell."
  exit 1; }
SHELL=/bin/sh kitty-session-convert \
  < grid/codex-indirect-without-id.json \
  > state/codex-indirect-without-id.session
grep -qxF \
  'launch --cwd /tmp --title w1 /bin/sh' \
  state/codex-indirect-without-id.session || {
  cat state/codex-indirect-without-id.session
  echo "FAIL(C/convert): an indirect shell wrapper replayed a Codex"
  echo "  positional prompt instead of opening a clean user shell."
  exit 1; }

# A background `claude --print` sharing the PTY must never replace the
# root Codex TUI. `mixed-root` carries Kitty's stable launch argv;
# `mixed-shell` models an agent entered from zsh and carries only the
# exact typed snapshot identity. Converter and restore must agree.
for label in mixed-root mixed-shell; do
  case "$label" in
    mixed-root) expected_title=w41 ;;
    mixed-shell) expected_title=w42 ;;
  esac
  SHELL=/bin/sh kitty-session-convert < "grid/$label.json" \
    > "state/$label.session"
  grep -qxF \
    "launch --cwd /tmp --title $expected_title /usr/bin/codex resume cccc3333-cccc-4333-8333-cccccccccccc" \
    "state/$label.session" || {
    cat "state/$label.session"
    echo "FAIL(C/$label): background Haiku replaced root Codex in"
    echo "  last.session instead of exact Codex UUID restore."
    exit 1; }

  cache="$PWD/state/cache-$label"
  rm -rf "$cache"
  mkdir -p "$cache/kitty-session"
  cp "grid/$label.json" "$cache/kitty-session/snapshot.json"
  XDG_CACHE_HOME="$cache" SHELL=/bin/sh \
    kitty-restore-session --dump-panes > "state/$label.panes.json"
  jq -e --arg sid 'cccc3333-cccc-4333-8333-cccccccccccc' '
    .[0].agent_kind == "codex"
    and .[0].cmd == ["/usr/bin/codex", "resume", $sid]
  ' "state/$label.panes.json" >/dev/null || {
    cat "state/$label.panes.json"
    echo "FAIL(C/$label): restore planner selected background Haiku"
    echo "  instead of exact root Codex UUID."
    exit 1; }
  if grep -Eq -- '--print|haiku' \
      "state/$label.session" "state/$label.panes.json"; then
    echo "FAIL(C/$label): headless Haiku argv survived owner selection."
    exit 1
  fi
done

# Without stable or exact ownership, mixed interactive agents are
# ambiguous. All noninteractive Claude entry modes are likewise never
# restorable panes. Both paths fail safe to the user's shell.
for label in mixed-ambiguous claude-print-short claude-print-long \
             claude-bg-short claude-bg-long; do
  SHELL=/bin/sh kitty-session-convert < "grid/$label.json" \
    > "state/$label.session"
  grep -qE '^launch --cwd /tmp --title w[0-9]+ /bin/sh$' \
    "state/$label.session" || {
    cat "state/$label.session"
    echo "FAIL(C/$label): unsafe agent argv replayed instead of shell."
    exit 1; }

  cache="$PWD/state/cache-$label"
  rm -rf "$cache"
  mkdir -p "$cache/kitty-session"
  cp "grid/$label.json" "$cache/kitty-session/snapshot.json"
  XDG_CACHE_HOME="$cache" SHELL=/bin/sh \
    kitty-restore-session --dump-panes > "state/$label.panes.json"
  jq -e '.[0].agent_kind == null and .[0].cmd == ["/bin/sh"]' \
    "state/$label.panes.json" >/dev/null || {
    cat "state/$label.panes.json"
    echo "FAIL(C/$label): restore planner guessed an unsafe agent."
    exit 1; }
done

# --- Phase D: snapshot retention ---
# Thresholds are read from the deployed script, so renaming them fails this
# phase.
commit_bin=$(command -v kitty-session-commit)
KEEP=$(sed -n 's/^HISTORY_KEEP = \([0-9]*\)$/\1/p' "$commit_bin")
GRACE=$(sed -n 's/^COLLAPSE_GRACE_S = \([0-9]*\)$/\1/p' "$commit_bin")
MINP=$(sed -n 's/^HISTORY_MIN_PANES = \([0-9]*\)$/\1/p' "$commit_bin")
echo "retention inputs: KEEP=$KEEP GRACE=$GRACE MIN_PANES=$MINP"
for v in "$KEEP" "$GRACE" "$MINP"; do
  [ -n "$v" ] || {
    echo "FAIL(D): a retention input is missing from the deployed"
    echo "  kitty-session-commit — the numbers below would be"
    echo "  asserting against nothing."
    exit 1; }
done

mkdir -p sess cands
for n in 1 3 5 6; do
  python3 @mkSnapshot@ "$n" "cands/c$n.json"
done
python3 @mkSnapshot@ 3 "cands/c3-plus-overlay.json" internal

commit_rc() { # <candidate>
  local rc=0
  kitty-session-commit "$PWD/sess" < "$1" || rc=$?
  echo "$rc"
}
real_panes() { # <snapshot>
  jq '[.[].tabs[].windows[]] | length' "$1"
}
age_out() { # push snapshot.json's mtime past the grace window
  touch -d "@$(( $(date +%s) - GRACE - 60 ))" sess/snapshot.json
}
# Name-based, not glob-based: stdenv runs with nullglob, so an
# unmatched `ls history/*-1p.json` silently lists the whole
# directory and reads as a match.
have_hist() { # <pane-count>
  ls sess/history 2>/dev/null | grep -q -- "-$1p\.json\$"
}

# D1 — first snapshot commits, nothing to rotate yet.
[ "$(commit_rc cands/c6.json)" -eq 0 ] || {
  echo "FAIL(D1): first snapshot refused"; exit 1; }
[ "$(real_panes sess/snapshot.json)" -eq 6 ] || {
  echo "FAIL(D1): committed snapshot is not the candidate"; exit 1; }

# D2: a 1-pane snapshot one tick after a 6-pane one must not overwrite it.
[ "$(commit_rc cands/c1.json)" -eq 3 ] || {
  echo "FAIL(D2): a 6-pane snapshot was overwritten by a 1-pane one"
  echo "  within the grace window — this is the 2026-09-04 loss."
  exit 1; }
[ "$(real_panes sess/snapshot.json)" -eq 6 ] || {
  echo "FAIL(D2): prior good snapshot was not preserved"; exit 1; }

# D3: the guard counts real panes. 3 real + 1 error overlay is a collapse
# from 6; counting the overlay would make it 4 and let it through.
[ "$(commit_rc cands/c3-plus-overlay.json)" -eq 3 ] || {
  echo "FAIL(D3): a kitty overlay window padded the pane count and"
  echo "  disarmed the collapse guard."
  exit 1; }
[ "$(real_panes sess/snapshot.json)" -eq 6 ] || {
  echo "FAIL(D3): prior good snapshot was not preserved"; exit 1; }

# D4 — an ordinary shrink (6 -> 5) is not a collapse; it commits and
# rotates the outgoing 6-pane snapshot into history.
[ "$(commit_rc cands/c5.json)" -eq 0 ] || {
  echo "FAIL(D4): a normal one-pane close was treated as a crash"
  exit 1; }
[ "$(real_panes sess/snapshot.json)" -eq 5 ] || {
  echo "FAIL(D4): candidate was not committed"; exit 1; }
have_hist 6 || {
  ls -la sess/history 2>&1 || true
  echo "FAIL(D4): the outgoing 6-pane snapshot was not retained"
  exit 1; }

# D5: history holds distinct topologies, not ticks, so a session idling at
# one size cannot flush it.
[ "$(commit_rc cands/c5.json)" -eq 0 ] || exit 1
before=$(ls sess/history | wc -l)
[ "$(commit_rc cands/c5.json)" -eq 0 ] || exit 1
[ "$(commit_rc cands/c5.json)" -eq 0 ] || exit 1
after=$(ls sess/history | wc -l)
[ "$before" -eq "$after" ] || {
  ls -la sess/history
  echo "FAIL(D5): repeated identical topologies each pushed a"
  echo "  history entry ($before -> $after); a stuck bad state"
  echo "  would evict every good one inside KEEP ticks."
  exit 1; }

# D6 — once the collapse has outlived the grace window it is
# believed: the user really did close those panes.
age_out
[ "$(commit_rc cands/c1.json)" -eq 0 ] || {
  echo "FAIL(D6): a collapse that persisted past the grace window"
  echo "  was still refused — snapshot.json would never catch up."
  exit 1; }
[ "$(real_panes sess/snapshot.json)" -eq 1 ] || {
  echo "FAIL(D6): candidate was not committed"; exit 1; }

# D7 — a degenerate snapshot never enters history, so it can never
# evict a good one.
age_out
[ "$(commit_rc cands/c1.json)" -eq 0 ] || exit 1
if have_hist 1; then
  ls -la sess/history
  echo "FAIL(D7): a 1-pane snapshot was rotated into history; with"
  echo "  a 60s timer that alone would evict the recoverable"
  echo "  topologies inside KEEP ticks."
  exit 1
fi
for f in sess/history/*.json; do
  n=$(echo "$f" | sed 's/.*-\([0-9]*\)p\.json$/\1/')
  [ "$n" -ge "$MINP" ] || {
    echo "FAIL(D7): history holds a $n-pane snapshot, below the"
    echo "  declared HISTORY_MIN_PANES=$MINP"
    exit 1; }
done

# D8 — history is bounded at the declared depth, keeping the newest.
# Only growth, so the collapse guard never fires and every commit
# rotates a distinct count.
top=$(( KEEP + 8 ))
for n in $(seq 2 "$top"); do
  python3 @mkSnapshot@ "$n" "cands/grow.json"
  [ "$(commit_rc cands/grow.json)" -eq 0 ] || {
    echo "FAIL(D8): growth to $n panes was refused"; exit 1; }
done
got=$(ls sess/history | wc -l)
[ "$got" -eq "$KEEP" ] || {
  ls -la sess/history
  echo "FAIL(D8): history holds $got entries, declared depth is $KEEP"
  exit 1; }
have_hist "$(( top - 1 ))" || {
  ls -la sess/history
  echo "FAIL(D8): the newest rotation was pruned instead of the oldest"
  exit 1; }
if have_hist 2; then
  ls -la sess/history
  echo "FAIL(D8): the OLDEST rotation survived the prune"
  exit 1
fi

# D10: history keeps the freshest snapshot per topology size. A ring keyed
# on count alone skips rotating a fresh 6-pane snapshot as a duplicate of a
# stale one, so once a collapse outlives the grace window only the stale
# copy (old sids) remains.
mkdir -p sess2
python3 @mkSnapshot@ 6 cands/stale6.json - stale
python3 @mkSnapshot@ 6 cands/fresh6.json - fresh
python3 @mkSnapshot@ 1 cands/one.json - post-crash
commit2_rc() { # <candidate>
  local rc=0
  kitty-session-commit "$PWD/sess2" < "$1" || rc=$?
  echo "$rc"
}
markers() { # <snapshot> -> the distinct cwd markers it holds
  jq -r '[.[].tabs[].windows[].cwd] | unique | join(",")' "$1"
}

[ "$(commit2_rc cands/stale6.json)" -eq 0 ] || {
  echo "FAIL(D10): first snapshot refused"; exit 1; }
[ "$(commit2_rc cands/fresh6.json)" -eq 0 ] || {
  echo "FAIL(D10): a same-size snapshot was refused"; exit 1; }
[ "$(commit2_rc cands/one.json)" -eq 3 ] || {
  echo "FAIL(D10): the collapse guard did not refuse 6 -> 1"; exit 1; }
touch -d "@$(( $(date +%s) - GRACE - 60 ))" sess2/snapshot.json
[ "$(commit2_rc cands/one.json)" -eq 0 ] || {
  echo "FAIL(D10): a collapse past the grace window was still refused"
  exit 1; }
echo "--- sess2/history after the replay ---"
: > state/hist-markers
for f in sess2/history/*.json; do
  echo "  $(basename "$f") -> $(markers "$f")"
  markers "$f" >> state/hist-markers
done
if ! grep -q 'fresh' state/hist-markers; then
  echo "FAIL(D10): the 6-pane snapshot that was live when kitty died"
  echo "  was destroyed without being rotated, because an older"
  echo "  entry happened to share its pane count. History keeps only"
  echo "  the stale copy, so the session ids needed to restore the"
  echo "  panes are unrecoverable — this is the 2026-09-04 loss with"
  echo "  the ring in place."
  exit 1
fi
# One slot per topology size: the fresh entry replaced the stale one, so a
# session that churns between two sizes cannot flush the ring.
[ "$(ls sess2/history | wc -l)" -eq 1 ] || {
  ls -la sess2/history
  echo "FAIL(D10): history holds more than one entry for a single"
  echo "  topology size; the ring is a slot per size, not a log."
  exit 1; }

# --- Phase E: kitty-panes-reflow ---
# Reflow moves a running kitty's panes into kitty-pane-add's 2x2-per-tab grid
# with `detach-window` re-parents, never respawning them. `--plan` renders the
# command sequence from a `kitty @ ls` payload on stdin, without a socket.
mkdir -p reflow
python3 @mkReflowFixtures@ "$PWD/reflow"

plan() { # <fixture-name>
  kitty-panes-reflow --plan \
    < "$PWD/reflow/$1.json" > "$PWD/state/plan-$1.json"
  echo "--- plan($1) ---"
  cat "$PWD/state/plan-$1.json"; echo
}

# E1: an already-canonical layout plans nothing, in every remainder shape,
# with a dragged divider (`bias`), and with kitty's error overlay sharing a
# pane's group.
for case in canonical-1 canonical-2 canonical-3 canonical-4 \
            canonical-4-plus-1 canonical-4-plus-2 \
            canonical-4-plus-3 canonical-4-biased \
            canonical-4-overlay; do
  plan "$case"
  jq -e '.noop == true and (.steps | length) == 0' \
    "$PWD/state/plan-$case.json" > /dev/null || {
    echo "FAIL(E1/$case): reflow planned work on a layout that is"
    echo "  already canonical. This command is meant to be safe to"
    echo "  run on a hunch; a detach storm across live claude panes"
    echo "  is the worst thing it can do."
    exit 1; }
done

# E2: the no-op is a no-op on the wire too: against the fake kitty, an
# already-canonical session produces an empty command log.
reflow_run() { # <fixture-name>
  export LS_JSON="$PWD/reflow/$1.json"
  export KITTY_CMD_LOG="$PWD/state/reflow-$1.log"
  : > "$KITTY_CMD_LOG"
  kitty-panes-reflow
  echo "--- kitty-panes-reflow($1) issued ---"
  cat "$KITTY_CMD_LOG"
}
reflow_run canonical-4
[ ! -s "$PWD/state/reflow-canonical-4.log" ] || {
  echo "FAIL(E2): reflow issued remote-control commands against an"
  echo "  already-canonical layout. Exit 0 with no detach and no"
  echo "  focus change is a hard requirement, not an optimisation."
  exit 1; }

# E3: control for E2. A stacked session does reach the wire, so E2 is not
# passing because the script is inert.
reflow_run stacked-6
grep -q 'detach-window' "$PWD/state/reflow-stacked-6.log" || {
  echo "FAIL(E3): reflow issued no detach-window for six stacked"
  echo "  panes — E2 above would then be vacuous."
  exit 1; }

# E4: the exact sequence. `detach-window --target-tab id:T` vsplits to the
# right of the target tab's active window, and `layout_action rotate 90` acts
# on the tab's active group, not --match, so each detach and rotate follows a
# focus. Each chunk opens by focusing its anchor because `--target-tab new`
# creates its tab in the current OS window.
C1='[["focus",1],["detach-new",1],["layout-splits",1],
     ["focus",1],["detach-to",2,1],
     ["focus",1],["detach-to",3,1],["focus",3],["rotate"],
     ["focus",2],["detach-to",4,1],["focus",4],["rotate"],
     ["focus",1],["equalize"]]'
# Spill tails: n%4 of 2, 1 and 3 panes in the second tab, each in
# its own canonical form, then focus back where the user was.
T6='[["focus",5],["detach-new",5],["layout-splits",5],
     ["focus",5],["detach-to",6,5],
     ["focus",5],["equalize"],["focus",1]]'
T5='[["focus",5],["detach-new",5],["layout-splits",5],
     ["focus",5],["equalize"],["focus",1]]'
T7='[["focus",5],["detach-new",5],["layout-splits",5],
     ["focus",5],["detach-to",6,5],
     ["focus",5],["detach-to",7,5],["focus",7],["rotate"],
     ["focus",5],["equalize"],["focus",1]]'
for spec in "stacked-5 $T5" "stacked-6 $T6" "stacked-7 $T7"; do
  case_name=${spec%% *}
  tail_json=${spec#* }
  plan "$case_name"
  want=$(jq -cn --argjson a "$C1" --argjson b "$tail_json" '$a + $b')
  jq -e --argjson want "$want" '.noop == false and .steps == $want' \
    "$PWD/state/plan-$case_name.json" > /dev/null || {
    echo "want: $want"
    echo "FAIL(E4/$case_name): planned sequence does not match the"
    echo "  one measured against real kitty 0.48.2."
    exit 1; }
done

# E5: a kitty overlay window gets no grid slot. `kitten __show_error__` is
# created with overlay_for=<window id>, so it joins that pane's group.
plan stacked-3-overlay
jq -e '[.steps[] | select(.[0] == "detach-new" or .[0] == "detach-to")]
       | length == 3' \
  "$PWD/state/plan-stacked-3-overlay.json" > /dev/null || {
  echo "FAIL(E5): three real panes plus one overlay did not plan as"
  echo "  three moves — the overlay took a grid slot."
  exit 1; }
jq -e '[.steps[] | .[1:] | .[]] | map(select(. == 90)) | length == 0' \
  "$PWD/state/plan-stacked-3-overlay.json" > /dev/null || {
  echo "FAIL(E5): the plan names kitty's overlay window (id 90)."
  exit 1; }

# E6 — a tab in `stack` layout has no `pairs` at all, so it can
# never be canonical and the rebuilt tab has to be switched to
# splits before anything is attached into it.
plan stack-layout
jq -e '.noop == false and
       ([.steps[] | select(.[0] == "layout-splits")] | length == 1)' \
  "$PWD/state/plan-stack-layout.json" > /dev/null || {
  echo "FAIL(E6): a stack-layout tab was either called canonical or"
  echo "  rebuilt without goto-layout splits."
  exit 1; }

# E7: four panes spread 2+2 over two tabs are misplaced; the canonical form
# for four is a single tab.
plan split-tabs-2-2
jq -e '.noop == false and
       ([.steps[] | select(.[0] == "detach-new")] | length == 1) and
       ([.steps[] | select(.[0] == "detach-to")] | length == 3)' \
  "$PWD/state/plan-split-tabs-2-2.json" > /dev/null || {
  echo "FAIL(E7): 2+2 across two tabs was not consolidated into one"
  echo "  canonical tab."
  exit 1; }

# E8: `kitty @ ls` returns a list of OS windows. Reflow plans only the
# focused one (panes 201..203): `detach-window --target-tab new` creates its
# tab in the current OS window, so planning another would scatter its panes.
plan two-os-windows
jq -e '.os_window == 2' \
  "$PWD/state/plan-two-os-windows.json" > /dev/null || {
  echo "FAIL(E8): reflow did not scope to the focused OS window."
  exit 1; }
jq -e '[.steps[] | .[1:] | .[]]
       | length > 0 and all(. >= 201 and . <= 203)' \
  "$PWD/state/plan-two-os-windows.json" > /dev/null || {
  echo "FAIL(E8): the plan reaches into a second OS window."
  exit 1; }
# E9: detaches and anchor focuses move the cursor, so the last step puts the
# user's focus back.
jq -e '.steps[-1] == ["focus", 201]' \
  "$PWD/state/plan-two-os-windows.json" > /dev/null || {
  echo "FAIL(E9): reflow does not restore the originally-focused"
  echo "  window."
  exit 1; }

# E10: reflow stays bound to the OS window it planned against: `--target-tab
# new` builds in the current OS window and `layout_action` acts on the active
# window, whatever --match says. The fake kitty reports another OS window
# focused from reflow's first command on; reflow must refuse.
(
  export LS_JSON="$PWD/reflow/stacked-6.json"
  export LS_JSON_2="$PWD/reflow/race-after.json"
  export LS_SWITCHED="$PWD/state/race-switched"
  export KITTY_CMD_LOG="$PWD/state/reflow-race.log"
  rm -f "$LS_SWITCHED"
  : > "$KITTY_CMD_LOG"
  rc=0
  kitty-panes-reflow 2> "$PWD/state/reflow-race.err" || rc=$?
  echo "--- reflow race: rc=$rc ---"
  cat "$PWD/state/reflow-race.err"
  echo "--- commands issued ---"
  cat "$KITTY_CMD_LOG"
  [ "$rc" -ne 0 ] || {
    echo "FAIL(E10): reflow reported success after the OS window it"
    echo "  planned against stopped being the current one."
    exit 1; }
  if grep -q 'detach-window' "$KITTY_CMD_LOG"; then
    echo "FAIL(E10): reflow detached a pane while a DIFFERENT OS"
    echo "  window was current, so the pane landed in a window the"
    echo "  plan never looked at. Failing loudly beats scattering."
    exit 1
  fi
  grep -qi 'os window' "$PWD/state/reflow-race.err" || {
    echo "FAIL(E10): the refusal does not say which OS window went"
    echo "  away; the user has to be able to tell this apart from a"
    echo "  crash."
    exit 1; }

  # E10b: the refusal must be visible. ctrl+shift+r runs reflow through
  # `launch --type=background`, whose stdout and stderr go to kitty's log, not
  # to any window, so the notice has to be an overlay.
  grep -q 'launch --type=overlay' "$KITTY_CMD_LOG" || {
    echo "FAIL(E10b): the refusal went to stderr only, which on the"
    echo "  ctrl+shift+r path is kitty's log. The user is left with"
    echo "  a part-rebuilt layout and no message."
    exit 1; }
  grep -qi 'part-rebuilt, run it again' "$KITTY_CMD_LOG" || {
    echo "FAIL(E10b): the overlay does not carry the refusal text,"
    echo "  so it says nothing about what happened or what to do."
    exit 1; }
  grep -q 'KITTY_SESSION_UI=1' "$KITTY_CMD_LOG" || {
    echo "FAIL(E10b): the notice overlay is not marked as this"
    echo "  module's own chrome, so a snapshot taken while it is up"
    echo "  restores it as a pane and the next reflow gives it a"
    echo "  grid slot."
    exit 1; }
) || exit 1

# E11: two reflows must not interleave. The lock is held for the whole run,
# so a second invocation refuses before issuing any command.
lockdir="$XDG_CACHE_HOME/kitty-session"
mkdir -p "$lockdir"
(
  export LS_JSON="$PWD/reflow/stacked-6.json"
  export KITTY_CMD_LOG="$PWD/state/reflow-locked.log"
  : > "$KITTY_CMD_LOG"
  rc=0
  flock -x "$lockdir/reflow.lock" kitty-panes-reflow \
    2> "$PWD/state/reflow-locked.err" || rc=$?
  echo "--- reflow under a held lock: rc=$rc ---"
  cat "$PWD/state/reflow-locked.err"
  [ "$rc" -ne 0 ] || {
    echo "FAIL(E11): a second concurrent reflow ran anyway; two of"
    echo "  them interleaving rebuild each other's half-finished"
    echo "  tabs."
    exit 1; }
  cat "$KITTY_CMD_LOG"
  if grep -qE '^(detach-window|focus-window|goto-layout|action)' \
       "$KITTY_CMD_LOG"; then
    echo "FAIL(E11): the refusal came after commands that MOVE"
    echo "  something had already been issued."
    exit 1
  fi
  # The one command it may issue is the notice overlay (see E10b).
  grep -q 'launch --type=overlay' "$KITTY_CMD_LOG" || {
    echo "FAIL(E11): the lock refusal is invisible on the"
    echo "  ctrl+shift+r path, where stderr goes to kitty's log."
    exit 1; }
  grep -qi 'another reflow is already running' "$KITTY_CMD_LOG" || {
    echo "FAIL(E11): the overlay does not say WHY reflow refused."
    exit 1; }
) || exit 1

# E12: an unanticipated exception gets the same treatment. execute()
# re-reads `kitty @ ls` between steps, so non-JSON from kitty raises
# JSONDecodeError mid-rebuild.
printf '%s\n' 'kitty: connection refused' > "$PWD/state/broken-ls"
(
  export LS_JSON="$PWD/reflow/stacked-6.json"
  export LS_JSON_2="$PWD/state/broken-ls"
  export LS_SWITCHED="$PWD/state/broken-switched"
  export KITTY_CMD_LOG="$PWD/state/reflow-broken.log"
  rm -f "$LS_SWITCHED"
  : > "$KITTY_CMD_LOG"
  rc=0
  kitty-panes-reflow 2> "$PWD/state/reflow-broken.err" || rc=$?
  echo "--- reflow against an unparseable ls: rc=$rc ---"
  tail -3 "$PWD/state/reflow-broken.err"
  echo "--- commands issued ---"
  cat "$KITTY_CMD_LOG"
  [ "$rc" -ne 0 ] || {
    echo "FAIL(E12): reflow reported success after dying mid-rebuild."
    exit 1; }
  grep -q 'launch --type=overlay' "$KITTY_CMD_LOG" || {
    echo "FAIL(E12): an unexpected exception left the user with a"
    echo "  part-rebuilt layout and nothing but a traceback in"
    echo "  kitty's log. Only the refusals anyone thought to write a"
    echo "  SystemExit for were audible."
    exit 1; }
  grep -q 'JSONDecodeError' "$KITTY_CMD_LOG" || {
    echo "FAIL(E12): the overlay does not name what went wrong, so"
    echo "  the user cannot tell a broken kitty from a bug here."
    exit 1; }
  grep -qi 'part-rebuilt' "$KITTY_CMD_LOG" || {
    echo "FAIL(E12): the overlay does not say the layout is"
    echo "  part-rebuilt, which is the one thing the user has to act"
    echo "  on."
    exit 1; }
  grep -q 'KITTY_SESSION_UI=1' "$KITTY_CMD_LOG" || {
    echo "FAIL(E12): the notice overlay is not marked as this"
    echo "  module's own chrome, so a snapshot taken while it is up"
    echo "  restores it as a pane."
    exit 1; }
  grep -q 'Traceback' "$PWD/state/reflow-broken.err" || {
    echo "FAIL(E12): surfacing the error swallowed the traceback, so"
    echo "  there is nothing left to debug from."
    exit 1; }
) || exit 1

# --- Phase F: a restored claude pane lands in claude-egress.slice --
# The slice is a security control: modules/nixos/claude-egress-observe.nix
# binds an nftables rule to that cgroup, so a Claude Code outside it is
# unobserved yet looks observed. Restore starts claude by execvp (pane 0) and
# by `kitty @ launch --` (panes 1..N); both must go through `_claude_slice`.

# F1 — pane 0's recorded launch argv is the slice launcher, with
# the exact canonical Claude resume argv inside it and no prompt.
pane0_json="$XDG_CACHE_HOME/kitty-session/pane0-launch.json"
echo "--- pane0-launch.json ---"; cat "$pane0_json"; echo
jq -e '.cmd[0] | endswith("/zsh")' "$pane0_json" > /dev/null || {
  echo "FAIL(F1): pane 0 is launched by execvp'ing claude directly,"
  echo "  so the restored session runs outside claude-egress.slice"
  echo "  while looking identical to a confined one."
  exit 1; }
jq -e '.cmd[1] == "-c"' "$pane0_json" > /dev/null || {
  echo "FAIL(F1): the launcher shell does not run a command string."
  exit 1; }
jq -e '.cmd[2] | test("source .*zshrc")' "$pane0_json" > /dev/null || {
  echo "FAIL(F1): the launcher never reads the rc that defines"
  echo "  _claude_slice, so every restored claude pane would take"
  echo "  the unobserved fallback."
  exit 1; }
jq -e '.cmd[2] | test("_claude_slice")' "$pane0_json" > /dev/null || {
  echo "FAIL(F1): the launcher does not call _claude_slice — the"
  echo "  single definition of the slice policy."
  exit 1; }
jq -e '.cmd[3] | endswith("/claude")' "$pane0_json" > /dev/null || {
  echo "FAIL(F1): the recorded claude path is not passed through as"
  echo "  \$0, so the fallback branch has nothing to exec."
  exit 1; }
jq -e '.cmd | map(select(test("restored by kitty"))) | length == 0' \
  "$pane0_json" > /dev/null || {
  echo "FAIL(F1): recovery context leaked back into argv."
  exit 1; }
jq -e '.cmd | index("--resume") != null' "$pane0_json" > /dev/null || {
  echo "FAIL(F1): the resume argv did not survive being wrapped."
  exit 1; }

# F2: the fallback is loud. Nothing defines _claude_slice in this sandbox, so
# --exec-pane0 took the degraded branch: it must say so and still start the
# session.
grep -q 'claude-egress: UNOBSERVED' state/pane0-stderr || {
  echo "FAIL(F2): the launcher fell back to running claude outside"
  echo "  the slice without saying so. A session that is unobserved"
  echo "  but looks observed is the whole failure this guards."
  exit 1; }

# F3: panes 1..N take the same path, so the wrapper must be in the argv that
# reaches `kitty @ launch --`. kitty-restore-session finds kitty by globbing
# /tmp/kitty.sock-* (it runs before kitty exists); the build sandbox has a
# private, empty /tmp, so a stand-in planted there reaches no live socket.
: > /tmp/kitty.sock-1
export LS_JSON="$PWD/grid/two-real.json"
export KITTY_CMD_LOG="$PWD/state/restore-launch.log"
: > "$KITTY_CMD_LOG"
kitty-restore-session
echo "--- restore issued ---"; cat "$KITTY_CMD_LOG"
grep -q '^launch .*_claude_slice' "$KITTY_CMD_LOG" || {
  echo "FAIL(F3): a restored claude pane was launched as a bare"
  echo "  claude, so panes 1..N run outside claude-egress.slice."
  exit 1; }
# Control: the shell pane in the same restore is not wrapped; a shell in the
# slice would distort the egress report.
[ "$(grep -c '^launch .*_claude_slice' "$KITTY_CMD_LOG")" -eq 1 ] || {
  echo "FAIL(F3): the wrapper was applied to something that is not"
  echo "  claude — over-wrapping poisons the observed cgroup."
  exit 1; }
grep -qF -- "--env KITTY_RESTORE_NOTE=" "$KITTY_CMD_LOG" || {
  echo "FAIL(F3): a later restored agent pane did not receive its"
  echo "  recovery-note path through kitty-pane-add."
  exit 1; }

before_launches=$(wc -l < "$KITTY_CMD_LOG")
bad_env_rc=0
kitty-pane-add --env 'bad-name=value' -- /bin/sh \
  2> state/bad-env.err || bad_env_rc=$?
[ "$bad_env_rc" -ne 0 ] || {
  echo "FAIL(F3): kitty-pane-add accepted an invalid environment name"
  exit 1; }
[ "$(wc -l < "$KITTY_CMD_LOG")" -eq "$before_launches" ] || {
  echo "FAIL(F3): invalid --env still reached kitty remote control"
  exit 1; }

# F4: consumers must see through the launcher. kitty records
# `window.cmdline` as what it spawned, the launcher after a restore, and that
# field identifies a zombie pane (claude gone, an orphaned stdio MCP server
# still holding the pty).
ZSID="99999999-8888-7777-6666-555555555555"
printf '%s\t%s\t%s\t%s\n' 501 "$ZSID" /tmp 0 > state/zombie.tsv
jq -c --arg sid "$ZSID" '
  [{tabs: [{windows: [{
     id: 501, cwd: "/tmp", title: "zombie",
     cmdline: .cmd,
     foreground_processes: [{cmdline: ["/nix/store/x/bin/node",
                                       "mcp-server"]}]
   }]}]}]' "$pane0_json" > state/zombie-ls.json
KITTY_ENRICH_TEST=1 KITTY_ENRICH_TSV="$PWD/state/zombie.tsv" \
  kitty-session-enrich < state/zombie-ls.json > state/zombie-out.json
echo "--- enriched zombie ---"; cat state/zombie-out.json; echo
jq -e --arg sid "$ZSID" \
  '.[0].tabs[0].windows[0].claude_session_id == $sid' \
  state/zombie-out.json > /dev/null || {
  echo "FAIL(F4): a pane whose window cmdline is the claude-egress"
  echo "  launcher was not recognised as a claude pane, so it lost"
  echo "  its session id and the next restore would relaunch the"
  echo "  orphaned MCP server instead."
  exit 1; }

# F5: last.session can be fed back to `kitty --session`, so it renders
# claude panes through the slice launcher too, one directive per pane.
kitty-session-convert < state/zombie-ls.json > state/zombie.session
echo "--- converted zombie ---"; cat state/zombie.session
grep -q '^launch .*_claude_slice' state/zombie.session || {
  echo "FAIL(F5): last.session renders a claude pane as an"
  echo "  unconfined launch."
  exit 1; }
# One directive: the fixture's tab carries no `layout`, so the
# launch line is all convert emits for it.
python3 @mkLineCheck@ state/zombie.session 1 || {
  echo "FAIL(F5): wrapping a claude pane made last.session"
  echo "  multi-line, which kitty refuses outright."
  exit 1; }

# --- Phase G: a save that cannot commit must not stay green -----
# Only commit rc 0 regenerates last.session. Commit rc 3 (collapse guard) and
# enrich rc 2 (partial-snapshot guard) are designed outcomes and stay silent;
# any other rc must reach stderr and exit non-zero, which fails the unit.
# Bash resolves an exported function before PATH, so the real script runs
# with the three programs it calls replaced by functions.
save_bin=$(command -v kitty-session-save)
mkdir -p gsave
save_case() { # <label> <enrich-rc> <commit-rc>
  (
    export XDG_CACHE_HOME="$PWD/gsave/$1"
    mkdir -p "$XDG_CACHE_HOME/kitty-session"
    : > "$XDG_CACHE_HOME/kitty-session/snapshot.json"
    export KITTY_LISTEN_ON="unix:/nonexistent-fake"
    export G_ENRICH_RC="$2" G_COMMIT_RC="$3"
    kitty() { printf '[]\n'; }
    # Consumes stdin like the real enricher: a stub that exits
    # without reading gives the wrapper's `printf ... |` a SIGPIPE,
    # and under pipefail that races into enrich_rc.
    kitty-session-enrich() { cat >/dev/null; printf '[]\n'
                             return "$G_ENRICH_RC"; }
    kitty-session-commit() { return "$G_COMMIT_RC"; }
    kitty-session-convert() { printf 'layout splits\n'; }
    export -f kitty kitty-session-enrich kitty-session-commit \
              kitty-session-convert
    rc=0
    bash "$save_bin" > "$PWD/gsave/$1.out" \
      2> "$PWD/gsave/$1.err" || rc=$?
    echo "$rc"
  )
}
show_case() { # <label>
  echo "--- save($1) stderr ---"
  cat "gsave/$1.err"
}

# G1: control. A collapse-guard refusal exits 0, writes nothing to stderr
# and leaves last.session alone.
g1=$(save_case guard-refused 0 3); show_case guard-refused
[ "$g1" -eq 0 ] || {
  echo "FAIL(G1): a collapse-guard refusal (rc 3) failed the save"
  echo "  unit; it is the guard working, not a fault."
  exit 1; }
[ ! -s gsave/guard-refused.err ] || {
  echo "FAIL(G1): rc 3 wrote to stderr. At one tick a minute a"
  echo "  working guard would fill the journal."
  exit 1; }
[ ! -e gsave/guard-refused/kitty-session/last.session ] || {
  echo "FAIL(G1): last.session was regenerated from a snapshot the"
  echo "  guard refused to write."
  exit 1; }

# G2: any other commit rc means snapshots stopped updating, and must fail
# the unit.
g2=$(save_case commit-crashed 0 1); show_case commit-crashed
[ "$g2" -ne 0 ] || {
  echo "FAIL(G2): kitty-session-commit crashed and the save unit"
  echo "  still reported success. Snapshots stop updating forever"
  echo "  and nothing says so until the next crash restores stale"
  echo "  state."
  exit 1; }
grep -qi 'commit' gsave/commit-crashed.err || {
  echo "FAIL(G2): the failure is not named on stderr, so the"
  echo "  journal entry cannot be acted on."
  exit 1; }

# G3 — control: the enricher's partial-snapshot guard (rc 2) is
# also a designed outcome and stays quiet.
g3=$(save_case enrich-partial 2 0); show_case enrich-partial
[ "$g3" -eq 0 ] || {
  echo "FAIL(G3): the partial-snapshot guard (rc 2) failed the save"
  echo "  unit."
  exit 1; }
[ ! -s gsave/enrich-partial.err ] || {
  echo "FAIL(G3): rc 2 wrote to stderr."; exit 1; }

# G4 — and the same rule for an enricher that crashed.
g4=$(save_case enrich-crashed 1 0); show_case enrich-crashed
[ "$g4" -ne 0 ] || {
  echo "FAIL(G4): kitty-session-enrich crashed and the save unit"
  echo "  still reported success."
  exit 1; }
grep -qi 'enrich' gsave/enrich-crashed.err || {
  echo "FAIL(G4): the enricher failure is not named on stderr."
  exit 1; }

# G5 — control: the happy path still commits and re-renders
# last.session, so G2/G4 are not passing by breaking the save.
g5=$(save_case happy 0 0); show_case happy
[ "$g5" -eq 0 ] || {
  echo "FAIL(G5): a clean save failed."; exit 1; }
[ -s gsave/happy/kitty-session/last.session ] || {
  echo "FAIL(G5): last.session was not regenerated after a commit."
  exit 1; }

# --- Phase H: the stub kitty EXECUTES is not left in /tmp -------
# kitty runs the stub's launch directives, so the stub is a program: it must
# not sit at a fixed name in world-writable /tmp, and its writer must not
# follow a symlink planted at the path.
mkdir -p hstub
(
  export XDG_CACHE_HOME="$PWD/hstub"
  unset KITTY_STUB_PATH
  mkdir -p "$XDG_CACHE_HOME/kitty-session"
  cp "$PWD/fx/home/.cache/kitty-session/snapshot.json" \
     "$XDG_CACHE_HOME/kitty-session/snapshot.json"
  kitty-restore-session --emit-stub
) || { echo "FAIL(H1): --emit-stub failed with the default path"
       exit 1; }
[ -s hstub/kitty-session/stub-session ] || {
  ls -la hstub/kitty-session 2>&1 || true
  echo "FAIL(H1): the default stub is not written under the user's"
  echo "  own cache dir. A predictable name in world-writable /tmp"
  echo "  is a file kitty then executes."
  exit 1; }
# The sandbox's /tmp is private and starts empty, so this shows the default
# moved, not that something cleaned up.
[ ! -e /tmp/kitty-stub-session ] || {
  echo "FAIL(H1): a stub was still written to /tmp."; exit 1; }

# H2: writer and reader must agree on the default path, or kitty is fed a
# stale stub or none. PATH puts the fake kitty first, so the wrapper is
# found next to the package under test.
wrapper_bin="$(dirname "$(command -v kitty-restore-session)")/kitty"
grep -q 'kitty-session/stub-session' "$wrapper_bin" || {
  grep -n 'stub=' "$wrapper_bin" || true
  echo "FAIL(H2): the kitty wrapper still looks for the stub in the"
  echo "  old location, so the writer and the reader disagree."
  exit 1; }

# H2b: cold-start serialization begins before socket inspection and the
# stale-identity wipe. Hold the production lock, run the real wrapper with a
# harmless --version, and check the TSV while the contender is blocked.
wrapper_cache="$PWD/fx/wrapper-order-cache"
wrapper_dir="$wrapper_cache/kitty-session"
mkdir -p "$wrapper_dir"
printf '1\tclaude\t11111111-2222-4333-8444-555555555555\t/tmp\t0\n' \
  > "$wrapper_dir/pane-sessions.tsv"
exec 9>"$wrapper_dir/restore.lock"
flock -x 9
(
  export XDG_CACHE_HOME="$wrapper_cache"
  "$wrapper_bin" --version > state/wrapper-version.out \
    2> state/wrapper-version.err
) & wrapper_pid=$!
sleep 1
[ -s "$wrapper_dir/pane-sessions.tsv" ] || {
  cat state/wrapper-version.err || true
  echo "FAIL(H2b): wrapper deleted pane-sessions.tsv before acquiring"
  echo "  restore.lock; simultaneous cold starts can erase fresh rows"
  exit 1; }
flock -u 9
exec 9>&-
wait "$wrapper_pid" || {
  cat state/wrapper-version.err || true
  echo "FAIL(H2b): serialized wrapper did not resume after lock release"
  exit 1; }
[ ! -e "$wrapper_dir/pane-sessions.tsv" ] || {
  echo "FAIL(H2b): lock holder released but stale identity was not wiped"
  exit 1; }
grep -qi kitty state/wrapper-version.out || {
  cat state/wrapper-version.out state/wrapper-version.err || true
  echo "FAIL(H2b): ordinary no-session wrapper invocation did not run"
  exit 1; }

# H3: the write does not follow a symlink. _write_atomic writes <path>.tmp
# and renames it, so <path>.tmp is the name an attacker would plant.
mkdir -p hlink/kitty-session
echo "canary contents" > hlink/canary
ln -sfn "$PWD/hlink/canary" "$PWD/hlink/stub-session.tmp"
(
  export XDG_CACHE_HOME="$PWD/hlink"
  export KITTY_STUB_PATH="$PWD/hlink/stub-session"
  cp "$PWD/fx/home/.cache/kitty-session/snapshot.json" \
     "$XDG_CACHE_HOME/kitty-session/snapshot.json"
  kitty-restore-session --emit-stub
) 2> state/hlink.err || true
# The refusal surfaces as an ELOOP traceback from os.open; that is the pass
# case. The wrapper treats a failed --emit-stub as "launch plain kitty".
echo "--- symlink attempt stderr ---"; cat state/hlink.err
[ "$(cat hlink/canary)" = "canary contents" ] || {
  echo "canary now: $(cat hlink/canary)"
  echo "FAIL(H3): the stub writer followed a planted symlink and"
  echo "  overwrote the file it pointed at."
  exit 1; }

# --- Phase I: the session state is the user's alone -------------
# snapshot.json, the history ring and pane0-launch.json record cwds, titles,
# argv and claude session ids: not secret, but private.
mode_is() { # <path> <mode>
  local got
  got=$(stat -c %a "$1")
  [ "$got" = "$2" ] || {
    echo "FAIL(I): $1 is mode $got, want $2"
    exit 1; }
  echo "  $1 -> $got"
}
echo "--- session state modes ---"
mode_is sess/snapshot.json 600
mode_is sess/history 700
for f in sess/history/*.json; do mode_is "$f" 600; done
mode_is "$XDG_CACHE_HOME/kitty-session/pane0-launch.json" 600
mode_is hstub/kitty-session/stub-session 600

# And the directory the save wrapper creates on a fresh machine.
(
  export XDG_CACHE_HOME="$PWD/imode"
  export KITTY_LISTEN_ON="unix:/nonexistent-fake"
  kitty() { printf '[]\n'; }
  kitty-session-enrich() { cat >/dev/null; printf '[]\n'; }
  kitty-session-commit() { return 3; }
  export -f kitty kitty-session-enrich kitty-session-commit
  bash "$save_bin"
) || { echo "FAIL(I): the save wrapper failed on a fresh cache dir"
       exit 1; }
mode_is imode/kitty-session 700

# --- Phase J: the pane-0 launcher is never a pane's command ------
# kitty records a window's cmdline as what it spawned, so after a restore
# pane 0's cmdline is the `--exec-pane0` launcher and the next snapshot reads
# it back. A launch line with nothing after the flag would record
# `[kitty-restore-session, --exec-pane0]` as pane 0's command: an exec loop,
# or in pane N a duplicate of pane 0's `claude --resume <sid>`.
rs_exe=$(command -v kitty-restore-session)
mkdir -p jloop/kitty-session

# An orphaned stdio MCP server: what holds the pty in the zombie case.
cat > fakebin/orphan-mcp <<'STUB'
#!/bin/sh
: > "$ORPHAN_RAN"
exit 0
STUB
chmod +x fakebin/orphan-mcp
export ORPHAN_RAN="$PWD/state/orphan-ran"

# J1: a snapshot already carrying the poisoned record must not produce a
# stub that points back at the launcher.
jq -n --arg rs "$rs_exe" --arg orphan "$PWD/fakebin/orphan-mcp" '
  [{tabs:[{layout:"splits",windows:[{
     id: 1, cwd: "/tmp", title: "zombie pane 0",
     cmdline: [$rs, "--exec-pane0"],
     foreground_processes: [{cmdline: [$orphan]}]
   }]}]}]' > jloop/kitty-session/snapshot.json
(
  export XDG_CACHE_HOME="$PWD/jloop"
  export KITTY_STUB_PATH="$PWD/state/stub-jloop"
  kitty-restore-session --emit-stub
) || { echo "FAIL(J1): --emit-stub failed on the poisoned snapshot"
       exit 1; }
echo "--- poisoned-record stub ---"; cat state/stub-jloop
echo "--- poisoned-record pane0-launch.json ---"
cat jloop/kitty-session/pane0-launch.json; echo
jq -e '.cmd | (length < 2 or .[1] != "--exec-pane0")' \
  jloop/kitty-session/pane0-launch.json > /dev/null || {
  echo "FAIL(J1): pane 0's recorded command IS the pane-0 launcher."
  echo "  --exec-pane0 reads this file and execs it, which lands"
  echo "  back here: an exec loop at 100% CPU, session lost, and"
  echo "  nothing the user can do about it."
  exit 1; }
# The pane's live foreground process is all a poisoned record leaves, and the
# right answer when pane 0 is a shell. Asserted so that dropping the pane
# cannot pass as "not the launcher".
jq -e --arg orphan "$PWD/fakebin/orphan-mcp" '.cmd == [$orphan]' \
  jloop/kitty-session/pane0-launch.json > /dev/null || {
  echo "FAIL(J1): the launcher was stripped but nothing took its"
  echo "  place; pane 0 came back as neither its command nor what"
  echo "  is actually running in it."
  exit 1; }

# J2: executing that stub the way kitty does terminates.
rm -f "$ORPHAN_RAN"
jrc=0
timeout 10 python3 @mkStubExec@ state/stub-jloop </dev/null \
  > state/jloop.out 2> state/jloop.err || jrc=$?
echo "--- poisoned-record exec: rc=$jrc ---"; cat state/jloop.err
[ "$jrc" -ne 124 ] || {
  echo "FAIL(J2): pane 0 never stopped exec'ing itself — the timeout"
  echo "  killed it. This is the loop: 100% CPU, no pane, and the"
  echo "  snapshot that would restore the session is the one feeding"
  echo "  the loop."
  exit 1; }
[ -f "$ORPHAN_RAN" ] || {
  echo "FAIL(J2): pane 0 exec'd something other than the command the"
  echo "  stub named."
  exit 1; }

# J3: what kitty records for a pane 0 the current stub launched. The launch
# line's argv becomes `window.cmdline`, so it must unwrap back to claude, or
# a zombie pane 0 loses its identity and sid.
python3 @mkStubArgv@ "$KITTY_STUB_PATH" > state/stub-argv.json
echo "--- what kitty will record for pane 0 ---"
cat state/stub-argv.json; echo
jq -e '.[1] == "--exec-pane0" and (.[2] | endswith("/zsh"))' \
  state/stub-argv.json > /dev/null || {
  echo "FAIL(J3): the stub's launch line carries no argv after the"
  echo "  flag, so kitty records pane 0 as the launcher itself."
  exit 1; }
mkdir -p jzombie/kitty-session
jq -n --slurpfile argv state/stub-argv.json \
   --arg cwd "$PWD/fx/work" --arg sid "$SID" \
   --arg orphan "$PWD/fakebin/orphan-mcp" '
  [{tabs:[{layout:"splits",windows:[{
     id: 1, cwd: $cwd, title: "restored claude pane",
     cmdline: $argv[0],
     claude_session_id: $sid,
     foreground_processes: [{cmdline: [$orphan]}]
   }]}]}]' > jzombie/kitty-session/snapshot.json
(
  export XDG_CACHE_HOME="$PWD/jzombie"
  kitty-restore-session --dump-panes
) > state/jzombie-panes.json
echo "--- zombie pane 0, one restore later ---"
cat state/jzombie-panes.json; echo
jq -e --arg sid "$SID" '
  .[0].cmd as $c
  | ($c[0] | endswith("/claude")) and $c[1] == "--resume"
    and $c[2] == $sid' state/jzombie-panes.json > /dev/null || {
  echo "FAIL(J3): a zombie pane 0 launched by the current stub did"
  echo "  not come back as its own claude session. The pane-0"
  echo "  launcher has to be transparent to every consumer, exactly"
  echo "  as the claude-egress one is."
  exit 1; }

# J4: a bare --exec-pane0, which a pane restored from a poisoned snapshot
# runs, must not adopt pane0-launch.json's `claude --resume <sid>`: two panes
# on one session corrupt both.
export ARGV_OUT="$PWD/state/jbare-argv"
rm -f "$ARGV_OUT"
jrc=0
timeout 10 kitty-restore-session --exec-pane0 </dev/null \
  > state/jbare.out 2> state/jbare.err || jrc=$?
echo "--- bare --exec-pane0: rc=$jrc ---"; cat state/jbare.err
[ "$jrc" -ne 124 ] || {
  echo "FAIL(J4): a bare --exec-pane0 never terminated."; exit 1; }
[ ! -f "$ARGV_OUT" ] || {
  cat "$ARGV_OUT"
  echo "FAIL(J4): a launcher invocation that names no command still"
  echo "  started pane 0's claude session. A second pane on one"
  echo "  session corrupts it for both."
  exit 1; }

# J5 — and the guard is not just an argv shape. Anything that leads
# back into --exec-pane0 within the same process is a loop, however
# it got there; the marker survives execvp because the pid does.
cat > fakebin/pane0-relaunch <<STUB
#!/bin/sh
exec $rs_exe --exec-pane0 $PWD/fakebin/pane0-relaunch
STUB
chmod +x fakebin/pane0-relaunch
jrc=0
timeout 10 kitty-restore-session --exec-pane0 \
  "$PWD/fakebin/pane0-relaunch" </dev/null \
  > state/jindirect.out 2> state/jindirect.err || jrc=$?
echo "--- indirect loop: rc=$jrc ---"; cat state/jindirect.err
[ "$jrc" -ne 124 ] || {
  echo "FAIL(J5): pane 0's command led back into --exec-pane0 and"
  echo "  the launcher went round again. An exec loop has to be"
  echo "  structurally impossible, not merely unlikely."
  exit 1; }

# J6: last.session can be fed back to `kitty --session`, so the launcher
# must not be rendered into it either.
kitty-session-convert < jloop/kitty-session/snapshot.json \
  > state/jconv.session
echo "--- converted poisoned record ---"; cat state/jconv.session
if grep -q -- '--exec-pane0' state/jconv.session; then
  echo "FAIL(J6): last.session launches the pane-0 launcher as a"
  echo "  pane's command."
  exit 1
fi

# --- Phase K: the rc cannot swallow the pane -------------------
# The launcher reaches _claude_slice through the user's zsh rc. An rc that
# `exec`s or `exit`s for interactive shells (a tmux auto-attach line) never
# reaches the command: that loses a pane, or for pane 0, the stub's only
# window, all of kitty. Shell, flag and command string are read from
# pane0-launch.json, so this tests the launcher the writer emits.
slice_sh=$(jq -r '.cmd[0]' "$pane0_json")
slice_flag=$(jq -r '.cmd[1]' "$pane0_json")
jq -r '.cmd[2]' "$pane0_json" > state/slice-script
mkdir -p krc
cat > krc/.zshrc <<'RC'
_claude_slice() { print "SLICE-RAN: $*"; }
if [[ -o interactive ]]; then
  exec true
fi
RC
krc_out=$(
  HOME="$PWD/krc" ZDOTDIR="$PWD/krc" \
    "$slice_sh" "$slice_flag" "$(cat state/slice-script)" \
    /nonexistent-claude --resume K1 2>&1
) || true
echo "--- launcher under an rc that execs when interactive ---"
printf '%s\n' "$krc_out"
case "$krc_out" in
  *SLICE-RAN*) ;;
  *)
    echo "FAIL(K1): the rc pre-empted the launcher, so the pane's"
    echo "  command never ran. In pane 0 that closes kitty outright:"
    echo "  no terminal, no session, nothing to retry from."
    exit 1;;
esac

# K2: control. An rc that defines nothing still degrades loudly and still
# starts the session. Same rc directory minus the definition, so K1 cannot
# pass because the launcher stopped consulting the rc.
mkdir -p krc2
cat > krc2/.zshrc <<'RC'
typeset -g KRC2_SOURCED=1
RC
rm -f "$ORPHAN_RAN"
krc2_out=$(
  HOME="$PWD/krc2" ZDOTDIR="$PWD/krc2" \
    "$slice_sh" "$slice_flag" "$(cat state/slice-script)" \
    "$PWD/fakebin/orphan-mcp" 2>&1
) || true
echo "--- launcher under an rc with no _claude_slice ---"
printf '%s\n' "$krc2_out"
case "$krc2_out" in
  *"claude-egress: UNOBSERVED"*) ;;
  *)
    echo "FAIL(K2): an rc that does not define _claude_slice went"
    echo "  through silently. An unobserved session that looks"
    echo "  observed is the failure this guards."
    exit 1;;
esac
[ -f "$ORPHAN_RAN" ] || {
  echo "FAIL(K2): the fallback said UNOBSERVED and then did not"
  echo "  start the session. Observation degrades; the tool never"
  echo "  fails to start."
  exit 1; }

# --- Phase K3: the launcher against the rc the primary host really ships ---
# The deployed ~/.zshrc runs interactive init before defining `_claude_slice`,
# and the launcher sources it non-interactively. .zshenv comes too: it sets
# ZSH, ZSH_CACHE_DIR and the PATH that resolves `claude`.
mkdir -p krc3/.local/bin
install -m 644 @deployedZshrc@ krc3/.zshrc
install -m 644 @deployedZshenv@ krc3/.zshenv
# The native-installer path the launcher resolves through
# `whence -p claude`. ARGV_OUT is how the fake records that it ran.
cp fakebin/claude krc3/.local/bin/claude
chmod +x krc3/.local/bin/claude
export ARGV_OUT="$PWD/state/k3-argv"

k3_run() { # <rc-dir> -> launcher output on stdout+stderr
  rm -f "$ARGV_OUT"
  HOME="$PWD/$1" ZDOTDIR="$PWD/$1" \
    "$slice_sh" "$slice_flag" "$(cat state/slice-script)" \
    "$PWD/$1/.local/bin/claude" --resume K3 2>&1 || true
}

k3_out=$(k3_run krc3)
echo "--- launcher under the DEPLOYED rc ---"
printf '%s\n' "$k3_out"
case "$k3_out" in
  *"_claude_slice is not defined in this shell"*)
    echo "FAIL(K3): sourcing the deployed rc from a NON-interactive"
    echo "  zsh left _claude_slice undefined, so the launcher took"
    echo "  the fallback. Every restored Claude Code pane then runs"
    echo "  outside claude-egress.slice while looking identical to a"
    echo "  confined one — the nftables rule is bound to that"
    echo "  cgroup's inode, so the egress report just under-counts."
    exit 1;;
esac
[ -f "$ARGV_OUT" ] || {
  echo "FAIL(K3): the launcher reached _claude_slice under the"
  echo "  deployed rc and then never started the session."
  exit 1; }
grep -q -- '--resume' "$ARGV_OUT" || {
  cat "$ARGV_OUT"
  echo "FAIL(K3): the argv did not survive the trip through the"
  echo "  deployed rc."
  exit 1; }

# K4: control for K3. The same deployed rc plus one line whose definitions
# do not survive a non-interactive source; the launcher must say so.
mkdir -p krc4/.local/bin
cp krc3/.zshenv krc4/.zshenv
cp krc3/.zshrc krc4/.zshrc
chmod u+w krc4/.zshrc
printf '%s\n' \
  'if [[ ! -o interactive ]]; then unfunction _claude_slice 2>/dev/null; fi' \
  >> krc4/.zshrc
cp fakebin/claude krc4/.local/bin/claude
chmod +x krc4/.local/bin/claude
k4_out=$(k3_run krc4)
echo "--- launcher under the deployed rc, interactive-only slice ---"
printf '%s\n' "$k4_out"
case "$k4_out" in
  *"_claude_slice is not defined in this shell"*) ;;
  *)
    echo "FAIL(K4): an rc that leaves _claude_slice undefined in a"
    echo "  non-interactive shell went through SILENTLY, so K3 above"
    echo "  cannot fail either and neither is asserting anything."
    exit 1;;
esac
[ -f "$ARGV_OUT" ] || {
  echo "FAIL(K4): the fallback announced UNOBSERVED and then did not"
  echo "  start the session."
  exit 1; }

# --- Phase L: a command a session line cannot carry is not lost ---
# line_argv() keeps the leading run of pane 0's argv free of str.splitlines()
# breaks. When the first element holds one (a directory name may contain any
# byte but '/' and NUL) nothing is left, and a bare `--exec-pane0` stub would
# bring pane 0 up as a shell while pane0-launch.json still holds the real
# argv.
mkdir -p lbreak/kitty-session
jq -n '
  [{tabs:[{layout:"splits",windows:[
    {id: 1, cwd: "/work", title: "pane0",
     cmdline: ["/opt/we\nird/bin/tool", "--flag"],
     foreground_processes: [{cmdline: ["/opt/we\nird/bin/tool",
                                       "--flag"]}]},
    {id: 2, cwd: "/work", title: "pane1",
     cmdline: ["/bin/sh"],
     foreground_processes: [{cmdline: ["/bin/sh"]}]}
  ]}]}]' > lbreak/kitty-session/snapshot.json
(
  export XDG_CACHE_HOME="$PWD/lbreak"
  export KITTY_STUB_PATH="$PWD/state/stub-lbreak"
  kitty-restore-session --emit-stub 2> "$PWD/state/lbreak-emit.err"
) || { echo "FAIL(L1): --emit-stub failed outright"; exit 1; }
echo "--- unrepresentable-argv stub ---"; cat state/stub-lbreak
echo "--- what it said ---"; cat state/lbreak-emit.err

# L1 — the launcher is never emitted bare.
if grep -q -- '--exec-pane0' state/stub-lbreak; then
  grep -qE -- '--exec-pane0 [^ ]' state/stub-lbreak || {
    echo "FAIL(L1): the stub carries the pane-0 launcher with NO"
    echo "  argv after it. That record is what pointed pane 0's"
    echo "  cmdline back at the launcher; the exec-time guard turns"
    echo "  it into a bare shell and the user's command is gone."
    exit 1; }
fi
python3 @mkLineCheck@ state/stub-lbreak 1 || {
  echo "FAIL(L1): the stub is not a single line."; exit 1; }

# L2: the command is not lost. It cannot ride a session-file line, so
# restore hands it to kitty-pane-add, where argv travels as a list.
(
  export XDG_CACHE_HOME="$PWD/lbreak"
  export LS_JSON="$PWD/grid/two-real.json"
  export KITTY_CMD_LOG="$PWD/state/lbreak-restore.log"
  : > "$KITTY_CMD_LOG"
  kitty-restore-session
  echo "--- restore issued (unrepresentable pane 0) ---"
  cat "$KITTY_CMD_LOG"
  grep -q 'ird/bin/tool' "$KITTY_CMD_LOG" || {
    echo "FAIL(L2): pane 0's command never reached kitty. The stub"
    echo "  could not carry it and nothing else picked it up, so a"
    echo "  restore silently replaced the user's pane 0 with a"
    echo "  shell."
    exit 1; }
  [ "$(grep -c '^launch ' "$KITTY_CMD_LOG")" -eq 2 ] || {
    echo "FAIL(L2): expected one launch per pane (pane 0 included,"
    echo "  because the stub did not start it)."
    exit 1; }
) || exit 1

# L3: control. With a representable pane 0 nothing changes: the stub carries
# the launcher, and restore still skips pane 0 rather than opening a copy.
mkdir -p lok/kitty-session
jq -n '
  [{tabs:[{layout:"splits",windows:[
    {id: 1, cwd: "/work", title: "pane0",
     cmdline: ["/usr/bin/tool", "--flag"],
     foreground_processes: [{cmdline: ["/usr/bin/tool", "--flag"]}]},
    {id: 2, cwd: "/work", title: "pane1",
     cmdline: ["/bin/sh"],
     foreground_processes: [{cmdline: ["/bin/sh"]}]}
  ]}]}]' > lok/kitty-session/snapshot.json
(
  export XDG_CACHE_HOME="$PWD/lok"
  export KITTY_STUB_PATH="$PWD/state/stub-lok"
  export LS_JSON="$PWD/grid/two-real.json"
  export KITTY_CMD_LOG="$PWD/state/lok-restore.log"
  kitty-restore-session --emit-stub
  echo "--- representable-argv stub ---"; cat state/stub-lok
  grep -qE -- '--exec-pane0 [^ ]' state/stub-lok || {
    echo "FAIL(L3): a perfectly representable pane-0 argv stopped"
    echo "  riding the launch line."
    exit 1; }
  : > "$KITTY_CMD_LOG"
  kitty-restore-session
  echo "--- restore issued (representable pane 0) ---"
  cat "$KITTY_CMD_LOG"
  [ "$(grep -c '^launch ' "$KITTY_CMD_LOG")" -eq 1 ] || {
    echo "FAIL(L3): restore re-added pane 0 even though the stub had"
    echo "  already started it, so every restore would grow an extra"
    echo "  pane."
    exit 1; }
) || exit 1

# --- Phase M: no-hook Codex restore binds before exec -----------
# Codex emits no SessionStart, hook or transcript event before the first user
# input, so the restore launcher binds the UUID to Kitty's numeric window id
# before exec'ing Codex. No SessionStart recorder runs here.
bootstrap_cache="$PWD/fx/bootstrap-cache"
bootstrap_state="$PWD/fx/bootstrap-state"
bootstrap_work="$PWD/fx/bootstrap-work"
mkdir -p "$bootstrap_cache/kitty-session" "$bootstrap_work"
sid_zero=01234567-89ab-4cde-8f01-23456789abcd
sid_later=89abcdef-0123-4567-89ab-cdef01234567

cat > fakebin/codex <<'STUB'
#!/bin/sh
printf 'codex\n' >> "$BOOTSTRAP_EXEC_LOG"
for arg in "$@"; do printf '%s\n' "$arg" >> "$BOOTSTRAP_EXEC_LOG"; done
STUB
cat > fakebin/bootstrap-safe-shell <<'STUB'
#!/bin/sh
printf 'safe-shell\n' >> "$BOOTSTRAP_EXEC_LOG"
for arg in "$@"; do printf '%s\n' "$arg" >> "$BOOTSTRAP_EXEC_LOG"; done
STUB
chmod +x fakebin/codex fakebin/bootstrap-safe-shell
codex_bin="$PWD/fakebin/codex"
safe_bin="$PWD/fakebin/bootstrap-safe-shell"
bootstrap_bin=$(command -v kitty-restore-session)
resume_json=$(jq -nc --arg codex "$codex_bin" --arg sid "$sid_later" \
  '[$codex, "resume", $sid]')
safe_json=$(jq -nc --arg safe "$safe_bin" '[$safe, "shared"]')

jq -n \
  --arg cwd "$bootstrap_work" --arg codex "$codex_bin" \
  --arg safe "$safe_bin" --arg sid0 "$sid_zero" \
  --arg sid2 "$sid_later" --arg restore "$bootstrap_bin" \
  --arg resume "$resume_json" --arg safeJson "$safe_json" '
  [{tabs: [{layout: "splits", windows: [
    {id: 1, cwd: $cwd, title: "codex zero",
     cmdline: [$safe, "shared"], codex_session_id: $sid0,
     foreground_processes: [{cmdline: [$codex]}]},
    {id: 2, cwd: $cwd, title: "codex later",
     cmdline: [$restore, "--bootstrap", $resume, $safeJson],
     codex_session_id: $sid2,
     foreground_processes: [{cmdline: [$codex, "resume", $sid2]}]}
  ]}]}]
' > "$bootstrap_cache/kitty-session/snapshot.json"
bootstrap_snapshot="$bootstrap_cache/kitty-session/snapshot.json"
cp "$bootstrap_snapshot" state/bootstrap-snapshot-good.json

export XDG_CACHE_HOME="$bootstrap_cache"
export XDG_STATE_HOME="$bootstrap_state"
export KITTY_STUB_PATH="$PWD/state/bootstrap-stub"
export KITTY_RESTORE_TIMEOUT_SECONDS=12

# A later Codex pane's snapshot shows the exact resume in
# foreground_processes but the bootstrap wrapper in window.cmdline. Loading
# keeps identity from the foreground/session binding and recovers the
# carried safe shell; saving must never make the bootstrap launcher the next
# generation's fallback.
kitty-restore-session --dump-panes > state/bootstrap-restored-panes.json
jq -e --arg codex "$codex_bin" --arg sid "$sid_later" \
  --arg safe "$safe_bin" '
  .[1].cmd == [$codex, "resume", $sid]
  and .[1].shell_cmd == [$safe, "shared"]
' state/bootstrap-restored-panes.json >/dev/null || {
  cat state/bootstrap-restored-panes.json
  echo "FAIL(bootstrap/reload): a restored later Codex pane did not"
  echo "  keep exact resume identity plus its independently carried"
  echo "  safe shell, or it adopted the bootstrap launcher as fallback."
  exit 1
}

malformed_launcher_fails_closed() { # <label> <launcher-json>
  local label="$1" launcher_json="$2"
  local case_cache="$PWD/fx/bootstrap-load-$label-cache"
  local case_state="$PWD/fx/bootstrap-load-$label-state"
  local case_panes="$PWD/state/bootstrap-load-$label-panes.json"
  mkdir -p "$case_cache/kitty-session"
  jq --argjson launcher "$launcher_json" \
    '.[0].tabs[0].windows[1].cmdline = $launcher' \
    state/bootstrap-snapshot-good.json \
    > "$case_cache/kitty-session/snapshot.json"
  (
    export XDG_CACHE_HOME="$case_cache"
    export XDG_STATE_HOME="$case_state"
    export KITTY_STUB_PATH="$PWD/state/bootstrap-load-$label-stub"
    kitty-restore-session --dump-panes > "$case_panes"
    kitty-restore-session --emit-stub
  )
  jq -e --arg codex "$codex_bin" --arg sid "$sid_later" '
    .[1].cmd == [$codex, "resume", $sid]
    and .[1].shell_cmd == ["/bin/sh"]
  ' "$case_panes" >/dev/null || {
    cat "$case_panes"
    echo "FAIL(bootstrap/load-$label): malformed launcher did not"
    echo "  preserve exact Codex identity while failing closed to /bin/sh."
    exit 1
  }
  local case_root="$case_state/claude/kitty-restore"
  local case_generation="$case_root/$(cat "$case_root/current")"
  jq -e --arg codex "$codex_bin" --arg sid "$sid_later" '
    .panes["2"].resume_argv == [$codex, "resume", $sid]
    and .panes["2"].safe_shell_argv == ["/bin/sh"]
  ' "$case_generation/manifest.json" >/dev/null || {
    cat "$case_generation/manifest.json"
    echo "FAIL(bootstrap/load-$label): save re-adopted a malformed"
    echo "  bootstrap launcher instead of persisting /bin/sh."
    exit 1
  }
}

wrong_count=$(jq -nc --arg restore "$bootstrap_bin" \
  --arg resume "$resume_json" '[$restore, "--bootstrap", $resume]')
bad_json=$(jq -nc --arg restore "$bootstrap_bin" \
  --arg safe "$safe_json" '[$restore, "--bootstrap", "{", $safe]')
non_argv=$(jq -nc --arg restore "$bootstrap_bin" \
  --arg resume "$resume_json" \
  '[$restore, "--bootstrap", $resume, "{\\\"not\\\":\\\"argv\\\"}"]')
recursive_safe=$(jq -nc --arg restore "$bootstrap_bin" \
  --arg resume "$resume_json" --arg safe "$safe_json" '
  [$restore, "--bootstrap", $resume,
   ([$restore, "--bootstrap", $resume, $safe] | tojson)]')
mismatched_resume=$(jq -nc --arg codex "$codex_bin" '
  [$codex, "resume", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"]')
mismatched_valid=$(jq -nc --arg restore "$bootstrap_bin" \
  --arg resume "$mismatched_resume" --arg safe "$safe_json" \
  '[$restore, "--bootstrap", $resume, $safe]')
malformed_launcher_fails_closed wrong-count "$wrong_count"
malformed_launcher_fails_closed bad-json "$bad_json"
malformed_launcher_fails_closed non-argv "$non_argv"
malformed_launcher_fails_closed recursion "$recursive_safe"
malformed_launcher_fails_closed mismatched-resume "$mismatched_valid"

kitty-restore-session --emit-stub

restore_root="$bootstrap_state/claude/kitty-restore"
[ "$(stat -c %a "$restore_root")" = 700 ] || {
  echo "FAIL(bootstrap): recovery root is not mode 0700"; exit 1; }
[ -f "$restore_root/current" ] || {
  echo "FAIL(bootstrap): no active generation pointer"; exit 1; }
[ "$(stat -c %a "$restore_root/current")" = 600 ] || {
  echo "FAIL(bootstrap): current is not mode 0600"; exit 1; }
token=$(cat "$restore_root/current")
case "$token" in
  generation-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
  *) echo "FAIL(bootstrap): generation token is not random 128-bit hex: $token"; exit 1 ;;
esac
generation="$restore_root/$token"
manifest="$generation/manifest.json"
pane0_launch="$generation/pane0-launch.json"
[ "$(stat -c %a "$generation")" = 700 ] || {
  echo "FAIL(bootstrap): generation is not mode 0700"; exit 1; }
for private in "$manifest" "$pane0_launch" \
  "$generation/pane-1.md" "$generation/pane-1.md.pending" \
  "$generation/pane-2.md" "$generation/pane-2.md.pending"; do
  [ -f "$private" ] && [ "$(stat -c %a "$private")" = 600 ] || {
    echo "FAIL(bootstrap): missing/non-private generation file $private"
    exit 1
  }
done
jq -e --arg token "$token" --arg cwd "$bootstrap_work" \
  --arg codex "$codex_bin" --arg safe "$safe_bin" \
  --arg sid0 "$sid_zero" --arg sid2 "$sid_later" \
  --arg note0 "$generation/pane-1.md" \
  --arg note2 "$generation/pane-2.md" '
  .generation == $token
  and (.deadline_monotonic | type == "number")
  and .panes["1"] == {
    ordinal: 1, kind: "codex", session_id: $sid0, cwd: $cwd,
    note_path: $note0, resume_argv: [$codex, "resume", $sid0],
    safe_shell_argv: [$safe, "shared"]
  }
  and .panes["2"] == {
    ordinal: 2, kind: "codex", session_id: $sid2, cwd: $cwd,
    note_path: $note2, resume_argv: [$codex, "resume", $sid2],
    safe_shell_argv: [$safe, "shared"]
  }
' "$manifest" >/dev/null || {
  cat "$manifest" 2>/dev/null || true
  echo "FAIL(bootstrap): manifest does not bind exact pane identities"
  exit 1
}
jq -e --slurpfile manifest "$manifest" '
  .generation == $manifest[0].generation
  and .ordinal == 1
  and .binding == $manifest[0].panes["1"]
' "$pane0_launch" >/dev/null || {
  cat "$pane0_launch" 2>/dev/null || true
  echo "FAIL(bootstrap): pane0-launch does not carry manifest binding"
  exit 1
}
for name in KITTY_RESTORE_BOOTSTRAP KITTY_RESTORE_ORDINAL \
  KITTY_RESTORE_NOTE KITTY_RESTORE_DEADLINE_MONOTONIC; do
  grep -q -- "--env $name=" "$KITTY_STUB_PATH" || {
    cat "$KITTY_STUB_PATH"
    echo "FAIL(bootstrap): pane zero omitted $name"; exit 1; }
done
grep -q -- '--exec-pane0' "$KITTY_STUB_PATH" || {
  echo "FAIL(bootstrap): pane zero bypasses --exec-pane0"; exit 1; }
if grep -qE -- "codex( |')+resume" "$KITTY_STUB_PATH"; then
  echo "FAIL(bootstrap): pane zero launches codex resume directly"
  exit 1
fi

# The parent creates later panes through the same bootstrap entrypoint.
export LS_JSON="$PWD/grid/two-real.json"
export KITTY_CMD_LOG="$PWD/state/bootstrap-parent-launches"
export KITTY_FAKE_WINDOW_ID=202
export KITTY_RESTORE_TEST=1 KITTY_RESTORE_TEST_LAUNCH_ONLY=1
: > "$KITTY_CMD_LOG"
kitty-restore-session
echo "--- bootstrap parent launches ---"; cat "$KITTY_CMD_LOG"
grep -q -- '--bootstrap' "$KITTY_CMD_LOG" || {
  echo "FAIL(bootstrap): parent did not launch the bootstrap wrapper"
  exit 1
}
if grep -qE -- "codex( |')+resume" "$KITTY_CMD_LOG"; then
  echo "FAIL(bootstrap): parent launched codex resume directly"
  exit 1
fi
[ "$(cat "$generation/pane-2.expected-window")" = 202 ] || {
  echo "FAIL(bootstrap): parent did not publish launch-returned window"
  exit 1
}

bootstrap_argv() { # <ordinal>
  jq -r --arg ordinal "$1" '
    (.panes[$ordinal].resume_argv | @json),
    (.panes[$ordinal].safe_shell_argv | @json)
  ' "$manifest"
}
mapfile -t pane1_args < <(bootstrap_argv 1)
mapfile -t pane2_args < <(bootstrap_argv 2)
deadline=$(jq -r '.deadline_monotonic' "$manifest")
note1="$generation/pane-1.md"
note2="$generation/pane-2.md"
# Pane zero enters bootstrap via the exact argv Kitty parsed from the
# one-line stub. No hook runs, yet its mapping must exist afterwards.
export BOOTSTRAP_EXEC_LOG="$PWD/state/bootstrap-pane0-exec"
: > "$BOOTSTRAP_EXEC_LOG"
KITTY_WINDOW_ID=201 python3 @mkStubExec@ "$KITTY_STUB_PATH" \
  2> state/bootstrap-pane0.err
grep -qP "^201\\tcodex\\t$sid_zero\\t$bootstrap_work\\t[0-9]+$" \
  "$bootstrap_cache/kitty-session/pane-sessions.tsv" || {
  cat "$bootstrap_cache/kitty-session/pane-sessions.tsv" || true
  echo "FAIL(bootstrap): pane zero no-hook mapping is missing"; exit 1; }
printf 'codex\nresume\n%s\n' "$sid_zero" > state/expected-pane0-exec
cmp -s state/expected-pane0-exec "$BOOTSTRAP_EXEC_LOG" || {
  cat "$BOOTSTRAP_EXEC_LOG"
  echo "FAIL(bootstrap): pane zero exec was not exact codex resume UUID"
  exit 1
}

# Later pane: pause after the durable row and bootstrap-bound receipt,
# before execvp; that ordering is what is tested.
export BOOTSTRAP_EXEC_LOG="$PWD/state/bootstrap-later-exec"
export KITTY_RESTORE_TEST=1
export KITTY_RESTORE_TEST_TRACE="$PWD/state/bootstrap-order"
export KITTY_RESTORE_TEST_PAUSE_AFTER_BOUND="$PWD/state/bootstrap-pause"
rm -f "$BOOTSTRAP_EXEC_LOG" "$KITTY_RESTORE_TEST_TRACE" \
  "$KITTY_RESTORE_TEST_PAUSE_AFTER_BOUND" \
  "$KITTY_RESTORE_TEST_PAUSE_AFTER_BOUND.release" \
  "$generation/pane-2.bootstrap-bound" \
  "$generation/pane-2.bootstrap-failed"
KITTY_RESTORE_BOOTSTRAP="$token" KITTY_RESTORE_ORDINAL=2 \
  KITTY_RESTORE_NOTE="$note2" \
  KITTY_RESTORE_DEADLINE_MONOTONIC="$deadline" \
  KITTY_WINDOW_ID=202 \
  "$bootstrap_bin" --bootstrap "${pane2_args[0]}" \
    "${pane2_args[1]}" & bootstrap_pid=$!
# Same 5 s cold-start allowance as the transaction harness. Bootstrap's own
# deadline is stricter, so this wait cannot mask a production timeout.
for unused in $(seq 1 250); do
  [ -e "$KITTY_RESTORE_TEST_PAUSE_AFTER_BOUND" ] && break
  sleep 0.02
done
[ -e "$KITTY_RESTORE_TEST_PAUSE_AFTER_BOUND" ] || {
  wait "$bootstrap_pid" || true
  echo "FAIL(bootstrap): after-bound test seam was never reached"
  exit 1
}
grep -qP "^202\\tcodex\\t$sid_later\\t$bootstrap_work\\t[0-9]+$" \
  "$bootstrap_cache/kitty-session/pane-sessions.tsv" || {
  cat "$bootstrap_cache/kitty-session/pane-sessions.tsv" || true
  echo "FAIL(bootstrap): mapping was not durable at bootstrap-bound"
  exit 1
}
[ -f "$generation/pane-2.bootstrap-bound" ] || {
  echo "FAIL(bootstrap): bound receipt missing before exec"; exit 1; }
printf '%s\n' file-fsync replace directory-fsync bootstrap-bound \
  > state/expected-bootstrap-order-before-exec
cmp -s state/expected-bootstrap-order-before-exec \
  "$KITTY_RESTORE_TEST_TRACE" || {
  cat "$KITTY_RESTORE_TEST_TRACE" 2>/dev/null || true
  echo "FAIL(bootstrap): registry durability order is incomplete"
  exit 1
}
[ ! -e "$BOOTSTRAP_EXEC_LOG" ] || {
  echo "FAIL(bootstrap): Codex exec happened before bootstrap-bound pause"
  exit 1
}
: > "$KITTY_RESTORE_TEST_PAUSE_AFTER_BOUND.release"
wait "$bootstrap_pid"
printf 'codex\nresume\n%s\n' "$sid_later" > state/expected-later-exec
cmp -s state/expected-later-exec "$BOOTSTRAP_EXEC_LOG" || {
  cat "$BOOTSTRAP_EXEC_LOG"
  echo "FAIL(bootstrap): later exec was not exact codex resume UUID"
  exit 1
}
printf 'exec\n' >> state/expected-bootstrap-order-before-exec
cmp -s state/expected-bootstrap-order-before-exec \
  "$KITTY_RESTORE_TEST_TRACE" || {
  cat "$KITTY_RESTORE_TEST_TRACE" 2>/dev/null || true
  echo "FAIL(bootstrap): exec did not follow durable receipt"
  exit 1
}
unset KITTY_RESTORE_TEST_PAUSE_AFTER_BOUND KITTY_RESTORE_TEST_TRACE

# Launch-carried resume and safe-shell argv are an independent copy of
# the resolved snapshot. A structurally valid manifest edit after those
# inputs are fixed must be detected, not copied into a later launch.
manifest_good="$PWD/state/bootstrap-manifest-good.json"
cp "$manifest" "$manifest_good"
mutated_sid=aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee
cat > fakebin/bootstrap-altered <<'STUB'
#!/bin/sh
printf 'altered\n' >> "$BOOTSTRAP_EXEC_LOG"
for arg in "$@"; do printf '%s\n' "$arg" >> "$BOOTSTRAP_EXEC_LOG"; done
STUB
chmod +x fakebin/bootstrap-altered
altered_bin="$PWD/fakebin/bootstrap-altered"

manifest_mismatch_fails_closed() { # <label> <manifest-safe-marker>
  local label="$1" safe_marker="$2"
  rm -f "$generation/pane-2.bootstrap-bound" \
    "$generation/pane-2.bootstrap-failed"
  printf '202\n' > "$generation/pane-2.expected-window"
  export BOOTSTRAP_EXEC_LOG="$PWD/state/bootstrap-manifest-$label-exec"
  : > "$BOOTSTRAP_EXEC_LOG"
  env XDG_CACHE_HOME="$bootstrap_cache" XDG_STATE_HOME="$bootstrap_state" \
    KITTY_RESTORE_TEST=1 KITTY_RESTORE_BOOTSTRAP="$token" \
    KITTY_RESTORE_ORDINAL=2 KITTY_RESTORE_NOTE="$note2" \
    KITTY_RESTORE_DEADLINE_MONOTONIC="$deadline" KITTY_WINDOW_ID=202 \
    BOOTSTRAP_EXEC_LOG="$BOOTSTRAP_EXEC_LOG" \
    "$bootstrap_bin" --bootstrap "${pane2_args[0]}" \
      "${pane2_args[1]}" </dev/null >/dev/null \
      2> "$PWD/state/bootstrap-manifest-$label.err" || true
  [ -f "$generation/pane-2.bootstrap-failed" ] || {
    cat "$PWD/state/bootstrap-manifest-$label.err"
    echo "FAIL(bootstrap/manifest-$label): failure receipt missing"
    exit 1
  }
  grep -qx "$safe_marker" "$BOOTSTRAP_EXEC_LOG" || {
    cat "$BOOTSTRAP_EXEC_LOG"
    echo "FAIL(bootstrap/manifest-$label): manifest safe shell did not run"
    exit 1
  }
  if grep -qx codex "$BOOTSTRAP_EXEC_LOG"; then
    echo "FAIL(bootstrap/manifest-$label): altered Codex argv executed"
    exit 1
  fi
  ! grep -q Traceback "$PWD/state/bootstrap-manifest-$label.err" || {
    cat "$PWD/state/bootstrap-manifest-$label.err"
    echo "FAIL(bootstrap/manifest-$label): traceback escaped"
    exit 1
  }
}

jq --arg altered "$altered_bin" --arg sid "$mutated_sid" '
  .panes["2"].session_id = $sid
  | .panes["2"].resume_argv = [$altered, "resume", $sid]
' "$manifest_good" > "$manifest"
chmod 600 "$manifest"
: > "$KITTY_CMD_LOG"
kitty-restore-session
grep -Fq -- "$sid_later" "$KITTY_CMD_LOG" \
  && ! grep -Fq -- "$mutated_sid" "$KITTY_CMD_LOG" \
  && ! grep -Fq -- "$altered_bin" "$KITTY_CMD_LOG" || {
  cat "$KITTY_CMD_LOG"
  echo "FAIL(bootstrap): later launch copied mutated manifest resume argv"
  exit 1
}
manifest_mismatch_fails_closed resume safe-shell

jq --arg altered "$altered_bin" '
  .panes["2"].safe_shell_argv = [$altered, "safe"]
' "$manifest_good" > "$manifest"
chmod 600 "$manifest"
: > "$KITTY_CMD_LOG"
kitty-restore-session
grep -Fq -- "$safe_bin" "$KITTY_CMD_LOG" \
  && grep -Fq -- 'shared' "$KITTY_CMD_LOG" \
  && ! grep -Fq -- "$altered_bin" "$KITTY_CMD_LOG" || {
  cat "$KITTY_CMD_LOG"
  echo "FAIL(bootstrap): later launch copied mutated manifest safe argv"
  exit 1
}
manifest_mismatch_fails_closed safe altered
cp "$manifest_good" "$manifest"
chmod 600 "$manifest"

malformed_manifest_fails_closed() { # <label> <jq-filter> <receipt>
  local label="$1" filter="$2" receipt="$3"
  jq "$filter" "$manifest_good" > "$manifest"
  chmod 600 "$manifest"
  rm -f "$generation/pane-2.bootstrap-bound" \
    "$generation/pane-2.bootstrap-failed"
  printf '202\n' > "$generation/pane-2.expected-window"
  export BOOTSTRAP_EXEC_LOG="$PWD/state/bootstrap-malformed-$label-exec"
  : > "$BOOTSTRAP_EXEC_LOG"
  env XDG_CACHE_HOME="$bootstrap_cache" XDG_STATE_HOME="$bootstrap_state" \
    KITTY_RESTORE_TEST=1 KITTY_RESTORE_BOOTSTRAP="$token" \
    KITTY_RESTORE_ORDINAL=2 KITTY_RESTORE_NOTE="$note2" \
    KITTY_RESTORE_DEADLINE_MONOTONIC="$deadline" KITTY_WINDOW_ID=202 \
    BOOTSTRAP_EXEC_LOG="$BOOTSTRAP_EXEC_LOG" \
    "$bootstrap_bin" --bootstrap "${pane2_args[0]}" \
      "${pane2_args[1]}" </dev/null >/dev/null \
      2> "$PWD/state/bootstrap-malformed-$label.err" || true
  [ ! -s "$BOOTSTRAP_EXEC_LOG" ] || {
    cat "$BOOTSTRAP_EXEC_LOG"
    echo "FAIL(bootstrap/malformed-$label): non-system fallback executed"
    exit 1
  }
  ! grep -q Traceback "$PWD/state/bootstrap-malformed-$label.err" || {
    cat "$PWD/state/bootstrap-malformed-$label.err"
    echo "FAIL(bootstrap/malformed-$label): traceback escaped"
    exit 1
  }
  if [ "$receipt" = yes ]; then
    [ -f "$generation/pane-2.bootstrap-failed" ] || {
      cat "$PWD/state/bootstrap-malformed-$label.err"
      echo "FAIL(bootstrap/malformed-$label): safe failure receipt missing"
      exit 1
    }
  else
    [ ! -e "$generation/pane-2.bootstrap-failed" ] || {
      echo "FAIL(bootstrap/malformed-$label): guessed an unsafe receipt"
      exit 1
    }
  fi
  [ -f "$note2.pending" ] || {
    echo "FAIL(bootstrap/malformed-$label): pending marker was claimed"
    exit 1
  }
}
malformed_manifest_fails_closed top-level-array '[.]' no
malformed_manifest_fails_closed panes-array '.panes = []' no
malformed_manifest_fails_closed scalar-entry \
  '.panes["2"] = "not-an-entry"' no
cp "$manifest_good" "$manifest"
chmod 600 "$manifest"

# A registry row is not sufficient success: the bound receipt itself
# must publish durably before Codex starts.
rm -f "$generation/pane-2.bootstrap-bound" \
  "$generation/pane-2.bootstrap-failed"
mkdir "$generation/pane-2.bootstrap-bound"
printf '202\n' > "$generation/pane-2.expected-window"
export BOOTSTRAP_EXEC_LOG="$PWD/state/bootstrap-receipt-failure-exec"
: > "$BOOTSTRAP_EXEC_LOG"
env XDG_CACHE_HOME="$bootstrap_cache" XDG_STATE_HOME="$bootstrap_state" \
  KITTY_RESTORE_TEST=1 KITTY_RESTORE_BOOTSTRAP="$token" \
  KITTY_RESTORE_ORDINAL=2 KITTY_RESTORE_NOTE="$note2" \
  KITTY_RESTORE_DEADLINE_MONOTONIC="$deadline" KITTY_WINDOW_ID=202 \
  BOOTSTRAP_EXEC_LOG="$BOOTSTRAP_EXEC_LOG" \
  "$bootstrap_bin" --bootstrap "${pane2_args[0]}" \
    "${pane2_args[1]}" </dev/null >/dev/null \
    2> state/bootstrap-receipt-failure.err || true
rmdir "$generation/pane-2.bootstrap-bound"
[ -f "$generation/pane-2.bootstrap-failed" ] || {
  cat state/bootstrap-receipt-failure.err
  echo "FAIL(bootstrap/receipt): failure receipt missing"; exit 1; }
grep -qx safe-shell "$BOOTSTRAP_EXEC_LOG" \
  && ! grep -qx codex "$BOOTSTRAP_EXEC_LOG" || {
  cat "$BOOTSTRAP_EXEC_LOG"
  echo "FAIL(bootstrap/receipt): Codex ran without a bound receipt"
  exit 1
}

bootstrap_failure() { # <label> <wid> <token> <ord> <note> <resume> <safe> <expected-mode> <fallback> [cache]
  local label="$1" wid="$2" supplied_token="$3" ordinal="$4"
  local supplied_note="$5" resume_json="$6" safe_json="$7"
  local expected_mode="$8" fallback="$9"
  local supplied_cache="${10:-$bootstrap_cache}"
  rm -f "$generation/pane-2.bootstrap-bound" \
    "$generation/pane-2.bootstrap-failed" \
    "$generation/pane-2.expected-window"
  case "$expected_mode" in
    match) printf '202\n' > "$generation/pane-2.expected-window" ;;
    mismatch) printf '999\n' > "$generation/pane-2.expected-window" ;;
    malformed) printf 'not-a-window\n' > "$generation/pane-2.expected-window" ;;
    missing) ;;
  esac
  export BOOTSTRAP_EXEC_LOG="$PWD/state/bootstrap-failure-$label"
  : > "$BOOTSTRAP_EXEC_LOG"
  env XDG_CACHE_HOME="$supplied_cache" XDG_STATE_HOME="$bootstrap_state" \
    KITTY_RESTORE_BOOTSTRAP="$supplied_token" \
    KITTY_RESTORE_ORDINAL="$ordinal" \
    KITTY_RESTORE_NOTE="$supplied_note" \
    KITTY_RESTORE_DEADLINE_MONOTONIC="$deadline" \
    BOOTSTRAP_EXEC_LOG="$BOOTSTRAP_EXEC_LOG" \
    ${wid:+KITTY_WINDOW_ID="$wid"} \
    "$bootstrap_bin" --bootstrap "$resume_json" "$safe_json" \
    >/dev/null 2> "$PWD/state/bootstrap-failure-$label.err" || true
  [ -f "$generation/pane-2.bootstrap-failed" ] || {
    cat "$PWD/state/bootstrap-failure-$label.err"
    echo "FAIL(bootstrap/$label): bootstrap-failed missing"; exit 1; }
  [ -f "$note2.pending" ] || {
    echo "FAIL(bootstrap/$label): pending marker was claimed"; exit 1; }
  case "$fallback" in
    recorded)
      grep -qx safe-shell "$BOOTSTRAP_EXEC_LOG" || {
        cat "$BOOTSTRAP_EXEC_LOG"
        echo "FAIL(bootstrap/$label): recorded safe shell did not run"
        exit 1
      }
      ;;
    system)
      [ ! -s "$BOOTSTRAP_EXEC_LOG" ] || {
        cat "$BOOTSTRAP_EXEC_LOG"
        echo "FAIL(bootstrap/$label): unverified fallback argv ran"
        exit 1
      }
      ;;
  esac
  if grep -qx codex "$BOOTSTRAP_EXEC_LOG"; then
    echo "FAIL(bootstrap/$label): Codex ran after identity failure"
    exit 1
  fi
}

altered_resume=$(jq -nc --arg codex "$codex_bin" --arg sid "$sid_later" \
  '[$codex, "--yolo", "resume", $sid]')
altered_safe=$(jq -nc --arg safe "$safe_bin" '[$safe, "changed"]')
stale_token=generation-ffffffffffffffffffffffffffffffff
bootstrap_failure missing-window "" "$token" 2 "$note2" \
  "${pane2_args[0]}" "${pane2_args[1]}" match recorded
bootstrap_failure malformed-window nope "$token" 2 "$note2" \
  "${pane2_args[0]}" "${pane2_args[1]}" match recorded
bootstrap_failure altered-note 202 "$token" 2 "$note1" \
  "${pane2_args[0]}" "${pane2_args[1]}" match recorded
bootstrap_failure altered-resume 202 "$token" 2 "$note2" \
  "$altered_resume" "${pane2_args[1]}" match recorded
bootstrap_failure altered-safe-shell 202 "$token" 2 "$note2" \
  "${pane2_args[0]}" "$altered_safe" match recorded
bootstrap_failure missing-expected 202 "$token" 2 "$note2" \
  "${pane2_args[0]}" "${pane2_args[1]}" missing recorded
bootstrap_failure mismatched-expected 202 "$token" 2 "$note2" \
  "${pane2_args[0]}" "${pane2_args[1]}" mismatch recorded
printf 'not-a-directory\n' > state/registry-cache-file
bootstrap_failure registry-writer 202 "$token" 2 "$note2" \
  "${pane2_args[0]}" "${pane2_args[1]}" match recorded \
  "$PWD/state/registry-cache-file"

bootstrap_unbound_failure() { # <label> <token> <ordinal>
  local label="$1" supplied_token="$2" ordinal="$3"
  rm -f "$generation/pane-2.bootstrap-failed" \
    "$generation/pane-$ordinal.bootstrap-failed"
  printf '202\n' > "$generation/pane-2.expected-window"
  export BOOTSTRAP_EXEC_LOG="$PWD/state/bootstrap-unbound-$label"
  : > "$BOOTSTRAP_EXEC_LOG"
  env XDG_CACHE_HOME="$bootstrap_cache" XDG_STATE_HOME="$bootstrap_state" \
    KITTY_RESTORE_BOOTSTRAP="$supplied_token" \
    KITTY_RESTORE_ORDINAL="$ordinal" KITTY_RESTORE_NOTE="$note2" \
    KITTY_RESTORE_DEADLINE_MONOTONIC="$deadline" KITTY_WINDOW_ID=202 \
    BOOTSTRAP_EXEC_LOG="$BOOTSTRAP_EXEC_LOG" \
    "$bootstrap_bin" --bootstrap "${pane2_args[0]}" \
      "${pane2_args[1]}" </dev/null >/dev/null \
      2> "$PWD/state/bootstrap-unbound-$label.err" || true
  [ ! -s "$BOOTSTRAP_EXEC_LOG" ] || {
    cat "$BOOTSTRAP_EXEC_LOG"
    echo "FAIL(bootstrap/$label): unbound argv executed"; exit 1; }
  [ ! -e "$generation/pane-2.bootstrap-failed" ] \
    && [ ! -e "$generation/pane-$ordinal.bootstrap-failed" ] || {
    echo "FAIL(bootstrap/$label): guessed an unbound receipt"; exit 1; }
  ! grep -q Traceback "$PWD/state/bootstrap-unbound-$label.err" || {
    cat "$PWD/state/bootstrap-unbound-$label.err"
    echo "FAIL(bootstrap/$label): traceback escaped"; exit 1; }
}
bootstrap_unbound_failure stale-token "$stale_token" 2
bootstrap_unbound_failure wrong-ordinal "$token" 7

# Carried argv never selects identity. Once token + ordinal + manifest
# structure bind pane 2, altering both carried values must publish failure
# and use the manifest safe shell, never either caller-supplied argv.
rm -f "$generation/pane-2.bootstrap-failed"
export BOOTSTRAP_EXEC_LOG="$PWD/state/bootstrap-bound-forged-argv"
: > "$BOOTSTRAP_EXEC_LOG"
env XDG_CACHE_HOME="$bootstrap_cache" XDG_STATE_HOME="$bootstrap_state" \
  KITTY_RESTORE_BOOTSTRAP="$token" KITTY_RESTORE_ORDINAL=2 \
  KITTY_RESTORE_NOTE="$note2" \
  KITTY_RESTORE_DEADLINE_MONOTONIC="$deadline" KITTY_WINDOW_ID=202 \
  BOOTSTRAP_EXEC_LOG="$BOOTSTRAP_EXEC_LOG" \
  "$bootstrap_bin" --bootstrap "$altered_resume" "$altered_safe" \
  </dev/null >/dev/null 2> state/bootstrap-bound-forged-argv.err || true
[ -f "$generation/pane-2.bootstrap-failed" ] || {
  cat state/bootstrap-bound-forged-argv.err
  echo "FAIL(bootstrap/bound-forged): failure receipt missing"; exit 1; }
grep -qx safe-shell "$BOOTSTRAP_EXEC_LOG" \
  && ! grep -qx codex "$BOOTSTRAP_EXEC_LOG" \
  && ! grep -qx changed "$BOOTSTRAP_EXEC_LOG" || {
  cat "$BOOTSTRAP_EXEC_LOG"
  echo "FAIL(bootstrap/bound-forged): wrong fallback argv executed"
  exit 1
}
unset KITTY_RESTORE_TEST KITTY_RESTORE_TEST_LAUNCH_ONLY \
  KITTY_RESTORE_TEST_PAUSE_AFTER_BOUND

# --- Phase N: restore/save transaction serialization ------------
# The saver must acquire the same lock nonblockingly before even asking
# Kitty for a socket snapshot. A successful no-op is observable both in
# the prior snapshot hashes and in the negative-control ls call log.
tx_cache="$PWD/fx/transaction-cache"
tx_state="$PWD/fx/transaction-state"
tx_dir="$tx_cache/kitty-session"
tx_root="$tx_state/claude/kitty-restore"
mkdir -p "$tx_dir" "$tx_root"
cp "$PWD/grid/two-real.json" "$tx_dir/snapshot.json"
printf 'prior exact session\n' > "$tx_dir/last.session"
jq '.[0].tabs[0].windows[0].cwd = "/changed-by-save"' \
  "$PWD/grid/two-real.json" > state/transaction-live.json
export XDG_CACHE_HOME="$tx_cache"
export XDG_STATE_HOME="$tx_state"
export LS_JSON="$PWD/state/transaction-live.json"
export KITTY_LS_CALLS="$PWD/state/transaction-ls-calls"
: > "$KITTY_LS_CALLS"

transaction_hashes() {
  sha256sum "$tx_dir/snapshot.json" "$tx_dir/last.session"
}
transaction_kitty() {
  if [ "$4" = ls ]; then
    printf 'ls\n' >> "$KITTY_LS_CALLS"
    cat "$LS_JSON"
    return 0
  fi
  return 2
}
kitty() { transaction_kitty "$@"; }
export -f transaction_kitty kitty

exec 7>"$tx_dir/restore.lock"
flock -x 7
before=$(transaction_hashes)
bash "$save_bin"
after=$(transaction_hashes)
[ "$before" = "$after" ] || {
  echo "FAIL(transaction/lock): saver changed snapshot state while"
  echo "  restore.lock was held across an in-progress cold restore."
  diff -u <(printf '%s\n' "$before") <(printf '%s\n' "$after") || true
  exit 1
}
[ ! -s "$KITTY_LS_CALLS" ] || {
  echo "FAIL(transaction/lock): saver discovered/captured Kitty before"
  echo "  its nonblocking restore.lock refusal."
  exit 1
}
[ ! -e "$tx_dir/candidate.json.tmp" ] || {
  echo "FAIL(transaction/lock): skipped saver left a candidate behind"
  exit 1
}
flock -u 7
exec 7>&-

# The guard is independently durable: after terminal restore failure the
# lock is released, but publication must still skip until a later cold
# restore succeeds. This negative control would publish changed live state
# if guard inspection were absent or happened after capture.
printf 'generation-fixture stage=failed\n' > "$tx_root/restore-incomplete"
chmod 600 "$tx_root/restore-incomplete"
: > "$KITTY_LS_CALLS"
before=$(transaction_hashes)
bash "$save_bin"
after=$(transaction_hashes)
[ "$before" = "$after" ] || {
  echo "FAIL(transaction/guard): saver replaced prior exact state while"
  echo "  restore-incomplete remained after a failed restore."
  exit 1
}
[ ! -s "$KITTY_LS_CALLS" ] || {
  echo "FAIL(transaction/guard): saver captured Kitty before refusing"
  echo "  the durable restore-incomplete guard."
  exit 1
}
unset -f transaction_kitty kitty

# Generation cleanup is bounded by topology, not by note ordinal names.
# Shrinking two restored agents to one activates only ordinal 1, keeps the
# immediately previous generation for diagnosis, and removes every older
# generation/temp/legacy artifact without following planted symlinks.
export XDG_CACHE_HOME="$bootstrap_cache"
export XDG_STATE_HOME="$bootstrap_state"
export KITTY_STUB_PATH="$PWD/state/bootstrap-retention-stub"
retention_root="$bootstrap_state/claude/kitty-restore"
retention_previous=$(cat "$retention_root/current")
retention_previous_dir="$retention_root/$retention_previous"
mv "$retention_previous_dir/pane-2.md.pending" \
  "$retention_previous_dir/pane-2.md.sending"
for suffix in aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
  bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; do
  mkdir -p "$retention_root/generation-$suffix"
  printf 'old\n' > "$retention_root/generation-$suffix/manifest.json"
done
mkdir -p "$retention_root/.generation-abandoned.tmp-fixture"
printf 'abandoned\n' \
  > "$retention_root/.generation-abandoned.tmp-fixture/manifest.json"
printf 'legacy\n' > "$retention_root/pane-99.md.pending"
printf 'retention-canary\n' > state/retention-canary
ln -s "$PWD/state/retention-canary" \
  "$retention_root/pane-98.md.uncertain"
jq '.[0].tabs[0].windows |= .[:1]' state/bootstrap-snapshot-good.json \
  > "$bootstrap_snapshot"
kitty-restore-session --emit-stub
retention_current=$(cat "$retention_root/current")
[ "$retention_current" != "$retention_previous" ] || {
  echo "FAIL(retention): cold restore reused a generation token"; exit 1; }
[ "$(find "$retention_root" -maxdepth 1 -type d \
    -name 'generation-*' | wc -l)" -eq 2 ] || {
  find "$retention_root" -maxdepth 1 -mindepth 1 -printf '%f\n'
  echo "FAIL(retention): active+previous generation bound was exceeded"
  exit 1
}
[ -d "$retention_root/$retention_current" ] \
  && [ -d "$retention_previous_dir" ] || {
  echo "FAIL(retention): active or immediately previous generation lost"
  exit 1
}
jq -e '.panes | keys == ["1"]' \
  "$retention_root/$retention_current/manifest.json" >/dev/null || {
  cat "$retention_root/$retention_current/manifest.json"
  echo "FAIL(retention): topology shrink kept obsolete ordinal state"
  exit 1
}
[ -f "$retention_previous_dir/pane-2.md.uncertain" ] \
  && [ ! -e "$retention_previous_dir/pane-2.md.sending" ] || {
  echo "FAIL(retention): stale sending marker was not reconciled"
  exit 1
}
[ ! -e "$retention_root/generation-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ] \
  && [ ! -e "$retention_root/generation-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ] \
  && [ ! -e "$retention_root/.generation-abandoned.tmp-fixture" ] \
  && [ ! -e "$retention_root/pane-99.md.pending" ] \
  && [ ! -e "$retention_root/pane-98.md.uncertain" ] || {
  echo "FAIL(retention): old/temp/legacy recovery state survived cleanup"
  exit 1
}
[ "$(cat state/retention-canary)" = retention-canary ] || {
  echo "FAIL(retention): legacy symlink cleanup followed its target"
  exit 1
}
[ "$(stat -c %a "$retention_root")" = 700 ] \
  && [ "$(stat -c %a "$retention_root/$retention_current")" = 700 ] \
  && [ "$(stat -c %a "$retention_root/$retention_current/manifest.json")" = 600 ] \
  && [ "$(stat -c %a "$retention_root/$retention_current/pane-1.md")" = 600 ] || {
  echo "FAIL(retention): private generation modes regressed"
  exit 1
}

# --- Phase O: one deadline covers launch through settlement -----
# This fake Kitty actually starts the in-pane bootstrap and reports its
# state transitions through `@ ls`. It lets the parent prove that a
# bootstrap wrapper is not settlement, that safe-shell failure is terminal
# but unsuccessful, and that every receipt-free path is deadline-bounded.
cat > fakebin/codex <<'STUB'
#!/bin/sh
: > "$TX_EXACT_READY"
exec sleep 30
STUB
cat > fakebin/transaction-safe <<'STUB'
#!/bin/sh
: > "$TX_SAFE_READY"
exec sleep 30
STUB
chmod +x fakebin/codex fakebin/transaction-safe
tx_codex="$PWD/fakebin/codex"
tx_safe="$PWD/fakebin/transaction-safe"
tx_sid=24682468-1357-4abc-8def-246824681357

cat > fakebin/kitty <<'STUB'
#!@python3@/bin/python3
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

args = sys.argv[1:]
command = args[3] if len(args) > 3 else ""
control = Path(os.environ["TX_CONTROL"])
control.mkdir(parents=True, exist_ok=True)

def generation():
    root = Path(os.environ["TX_ROOT"])
    return root / (root / "current").read_text().strip()

def window(cmdline, wid, cwd):
    return {
        "id": wid,
        "is_focused": wid == 101,
        "cwd": cwd,
        "title": "transaction",
        "cmdline": cmdline,
        "foreground_processes": [{"cmdline": cmdline}],
    }

if command == "ls":
    with (control / "ls-calls").open("a") as out:
        out.write("ls\n")
    if os.environ.get("TX_CALLER") == "saver":
        with (control / "saver-ls-calls").open("a") as out:
            out.write("ls\n")
    windows = [window(["/bin/sh"], 101, "/tmp")]
    launch_file = control / "launch.json"
    if launch_file.exists() and os.environ.get("TX_MODE") != "vanished":
        launch = json.loads(launch_file.read_text())
        gen = generation()
        failed = gen / "pane-2.bootstrap-failed"
        if (control / "safe-ready").exists() and failed.exists():
            shown = launch["safe"]
        elif (
            (control / "exact-ready").exists()
            and os.environ.get("TX_MODE") != "foreground-timeout"
        ):
            shown = launch["resume"]
        else:
            shown = launch["wrapper"]
        windows.append(window(shown, 202, launch["cwd"]))
    print(json.dumps([{"tabs": [{
        "is_focused": True,
        "layout": "splits",
        "windows": windows,
    }]}]))
    raise SystemExit(0)

if command == "send-text":
    with (control / "send-calls").open("a") as out:
        out.write("send\n")
    if os.environ.get("TX_MODE") == "disappear-after-preflight":
        (control / "send-zero-after-disappear").touch()
        raise SystemExit(0)
    (control / "draft-bytes").write_bytes(sys.stdin.buffer.read())
    raise SystemExit(0)

if command != "launch":
    raise SystemExit(0)

tail = args[4:]
env = os.environ.copy()
index = 0
while index < len(tail):
    item = tail[index]
    if item in {"--cwd", "--title", "--env"}:
        value = tail[index + 1]
        if item == "--env":
            name, data = value.split("=", 1)
            env[name] = data
        index += 2
    elif item.startswith("--"):
        index += 1
    else:
        break
cmd = tail[index:]
resume = json.loads(cmd[-2])
safe = json.loads(cmd[-1])
(control / "launch.json").write_text(json.dumps({
    "wrapper": cmd,
    "resume": resume,
    "safe": safe,
    "cwd": env.get("PWD", "/tmp"),
}))
env["KITTY_WINDOW_ID"] = "202"
env["TX_EXACT_READY"] = str(control / "exact-ready")
env["TX_SAFE_READY"] = str(control / "safe-ready")
if os.environ.get("TX_MODE") == "bound-failure":
    (generation() / "pane-2.bootstrap-bound").mkdir(exist_ok=True)
child = subprocess.Popen(
    cmd, env=env, stdin=subprocess.DEVNULL,
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
)
(control / "child-pid").write_text(str(child.pid))
if os.environ.get("TX_MODE") == "killed-wrapper":
    child.send_signal(signal.SIGKILL)
    child.wait()
if os.environ.get("TX_MODE") == "pause-launch-return":
    (control / "launch-paused").touch()
    release = control / "launch-release"
    while not release.exists():
        time.sleep(0.02)
if os.environ.get("TX_MODE") != "missing-launch-return":
    print("202")
STUB
chmod +x fakebin/kitty
# writeShellApplication prepends the real Kitty package to PATH. Export a
# shell shim so saver subprocesses exercise this phase's stateful fake too;
# Python subprocesses already find fakebin through the harness PATH.
transaction_probe_kitty() { "$PWD/fakebin/kitty" "$@"; }
kitty() { transaction_probe_kitty "$@"; }
export -f transaction_probe_kitty kitty

wait_for_file() { # <path> <label>
  local path="$1" label="$2"
  for unused in $(seq 1 250); do
    [ -e "$path" ] && return 0
    sleep 0.02
  done
  cat "$(dirname "$path")/restore.log" 2>/dev/null || true
  echo "FAIL(transaction/$label): timed out waiting for $path"
  return 1
}

prepare_transaction_case() { # <label> <timeout>
  TX_LABEL="$1"
  TX_CASE="$PWD/fx/transaction-$TX_LABEL"
  TX_CONTROL="$TX_CASE/control"
  TX_CACHE="$TX_CASE/cache"
  TX_STATE="$TX_CASE/state"
  TX_DIR="$TX_CACHE/kitty-session"
  TX_ROOT="$TX_STATE/claude/kitty-restore"
  mkdir -p "$TX_CONTROL" "$TX_DIR"
  jq -n --arg codex "$tx_codex" --arg safe "$tx_safe" \
    --arg sid "$tx_sid" '
    [{tabs: [{layout: "splits", windows: [
      {id: 1, cwd: "/tmp", title: "shell", cmdline: ["/bin/sh"],
       foreground_processes: [{cmdline: ["/bin/sh"]}]},
      {id: 2, cwd: "/tmp", title: "codex", cmdline: [$safe],
       codex_session_id: $sid,
       foreground_processes: [{cmdline: [$codex]}]}
    ]}]}]
  ' > "$TX_DIR/snapshot.json"
  printf 'prior exact last.session\n' > "$TX_DIR/last.session"
  export XDG_CACHE_HOME="$TX_CACHE" XDG_STATE_HOME="$TX_STATE"
  export KITTY_STUB_PATH="$TX_CASE/stub"
  export KITTY_RESTORE_TEST=1 KITTY_RESTORE_TIMEOUT_SECONDS="$2"
  export KITTY_LISTEN_ON=unix:/transaction-fixture
  export TX_LABEL TX_CASE TX_CONTROL TX_CACHE TX_STATE TX_DIR TX_ROOT
  export TX_EXACT_READY="$TX_CONTROL/exact-ready"
  export TX_SAFE_READY="$TX_CONTROL/safe-ready"
  kitty-restore-session --emit-stub
  TX_TOKEN=$(cat "$TX_ROOT/current")
  TX_GENERATION="$TX_ROOT/$TX_TOKEN"
  TX_BEFORE=$(sha256sum "$TX_DIR/snapshot.json" "$TX_DIR/last.session")
  export TX_TOKEN TX_GENERATION TX_BEFORE
}

start_transaction_restore() { # <mode>
  export TX_MODE="$1"
  kitty-restore-session > "$TX_CONTROL/restore.log" 2>&1 &
  TX_PARENT_PID=$!
  export TX_PARENT_PID
}

stop_transaction_child() {
  if [ -s "$TX_CONTROL/child-pid" ]; then
    kill "$(cat "$TX_CONTROL/child-pid")" 2>/dev/null || true
  fi
}

assert_transaction_preserved() { # <label>
  local label="$1" after
  after=$(sha256sum "$TX_DIR/snapshot.json" "$TX_DIR/last.session")
  [ "$TX_BEFORE" = "$after" ] || {
    echo "FAIL(transaction/$label): prior snapshot/last.session changed"
    exit 1
  }
  [ -f "$TX_GENERATION/pane-2.md.pending" ] || {
    echo "FAIL(transaction/$label): draft marker was claimed"; exit 1; }
  [ -f "$TX_ROOT/restore-incomplete" ] || {
    echo "FAIL(transaction/$label): incomplete guard was lost"; exit 1; }
  flock -n -x "$TX_DIR/restore.lock" true || {
    echo "FAIL(transaction/$label): restore.lock was not released"
    exit 1
  }
}

# Pre-registry pause: fake Kitty withholds the launch return while the
# child waits for expected-window. Saver must skip without one ls call.
prepare_transaction_case pre-bound 5
start_transaction_restore pause-launch-return
wait_for_file "$TX_CONTROL/launch-paused" pre-bound
TX_CALLER=saver bash "$save_bin"
[ ! -e "$TX_CONTROL/saver-ls-calls" ] || {
  echo "FAIL(transaction/pre-bound): saver reached ls during restore"
  exit 1
}
: > "$TX_CONTROL/launch-release"
wait "$TX_PARENT_PID"
[ ! -e "$TX_ROOT/restore-incomplete" ] || {
  cat "$TX_CONTROL/restore.log"
  echo "FAIL(transaction/pre-bound): successful restore kept guard"
  exit 1
}
stop_transaction_child

# Post-bound is still not settlement: the parent must remain alive and
# keep the lock until the wrapper execs exact Codex foreground argv.
prepare_transaction_case post-bound 5
export KITTY_RESTORE_TEST_PAUSE_AFTER_BOUND="$TX_CONTROL/after-bound"
start_transaction_restore normal
wait_for_file "$TX_CONTROL/after-bound" post-bound
kill -0 "$TX_PARENT_PID" || {
  echo "FAIL(transaction/post-bound): parent exited at bootstrap-bound"
  exit 1
}
TX_CALLER=saver bash "$save_bin"
[ ! -e "$TX_CONTROL/saver-ls-calls" ] || {
  echo "FAIL(transaction/post-bound): saver reached ls before settlement"
  exit 1
}
: > "$KITTY_RESTORE_TEST_PAUSE_AFTER_BOUND.release"
wait "$TX_PARENT_PID"
[ ! -e "$TX_ROOT/restore-incomplete" ] || {
  echo "FAIL(transaction/post-bound): exact settlement kept guard"
  exit 1
}
python3 -c 'from pathlib import Path; data = Path("'"$TX_CONTROL"'/draft-bytes").read_bytes(); assert data == b"Read $KITTY_RESTORE_NOTE."; assert b"\n" not in data and b"\r" not in data'
[ -f "$TX_GENERATION/pane-2.md.uncertain" ] \
  && [ ! -e "$TX_GENERATION/pane-2.md.pending" ] \
  && [ ! -e "$TX_GENERATION/pane-2.md.sending" ] || {
  echo "FAIL(transaction/post-bound): delivery state was not uncertain"
  exit 1
}
[ "$(wc -l < "$TX_CONTROL/send-calls")" -eq 1 ] || {
  echo "FAIL(transaction/post-bound): draft crossed send boundary twice"
  exit 1
}
grep -qP "^202\\tcodex\\t$tx_sid\\t/tmp\\t[0-9]+$" \
  "$TX_DIR/pane-sessions.tsv" || {
  echo "FAIL(transaction/post-bound): durable exact mapping disappeared"
  exit 1
}
stop_transaction_child
unset KITTY_RESTORE_TEST_PAUSE_AFTER_BOUND

bounded_failure() { # <mode> <stage>
  local mode="$1" stage="$2" start_ms end_ms elapsed
  prepare_transaction_case "$mode" 1
  start_ms=$(date +%s%3N)
  start_transaction_restore "$mode"
  wait "$TX_PARENT_PID" || true
  end_ms=$(date +%s%3N)
  elapsed=$((end_ms - start_ms))
  [ "$elapsed" -lt 4000 ] || {
    cat "$TX_CONTROL/restore.log"
    echo "FAIL(transaction/$mode): elapsed ${elapsed}ms exceeded shared deadline ceiling"
    exit 1
  }
  grep -Fq "generation=$TX_TOKEN ordinal=2 stage=$stage deadline expired" \
    "$TX_CONTROL/restore.log" || {
    cat "$TX_CONTROL/restore.log"
    echo "FAIL(transaction/$mode): precise deadline diagnostic missing"
    exit 1
  }
  assert_transaction_preserved "$mode"
  stop_transaction_child
}
bounded_failure missing-launch-return launch-return
bounded_failure killed-wrapper bootstrap-receipt
bounded_failure vanished expected-window
bounded_failure foreground-timeout foreground-settlement

# The registry writer shares the parent's deadline: holding its lock past
# the deadline must not leave an orphaned writer that binds and execs Codex
# after restore.lock is released.
deadline_failures=0
if ! (
  # --emit-stub inside prepare_transaction_case mints the deadline, so
  # the clock starts before it: time spent standing up the lock holder
  # below is already charged against the parent's budget.
  start_ms=$(date +%s%3N)
  prepare_transaction_case registry-lock-timeout 1
  (
    exec 9>"$TX_DIR/.pane-sessions.lock"
    flock -x 9
    : > "$TX_CONTROL/registry-lock-held"
    while [ ! -e "$TX_CONTROL/registry-lock-release" ]; do
      sleep 0.02
    done
  ) & registry_lock_pid=$!
  wait_for_file "$TX_CONTROL/registry-lock-held" registry-lock-timeout
  start_transaction_restore normal
  wait "$TX_PARENT_PID" || true
  elapsed=$(( $(date +%s%3N) - start_ms ))
  [ "$elapsed" -ge 800 ] || {
    cat "$TX_CONTROL/restore.log"
    echo "FAIL(transaction/registry-lock-timeout): parent gave up after ${elapsed}ms, before its 1s shared deadline"
    exit 1
  }
  [ "$elapsed" -lt 4000 ] || {
    cat "$TX_CONTROL/restore.log"
    echo "FAIL(transaction/registry-lock-timeout): parent ran ${elapsed}ms, past its 1s shared deadline"
    exit 1
  }
  [ ! -e "$TX_GENERATION/pane-2.bootstrap-bound" ] \
    && [ ! -e "$TX_CONTROL/exact-ready" ] || {
    echo "FAIL(transaction/registry-lock-timeout): bootstrap completed past parent deadline"
    exit 1
  }
  : > "$TX_CONTROL/registry-lock-release"
  wait "$registry_lock_pid"
  sleep 0.3
  [ ! -e "$TX_GENERATION/pane-2.bootstrap-bound" ] \
    && [ ! -e "$TX_CONTROL/exact-ready" ] \
    && ! grep -qP "^202\\tcodex\\t$tx_sid\\t/tmp\\t[0-9]+$" \
      "$TX_DIR/pane-sessions.tsv" 2>/dev/null || {
    cat "$TX_CONTROL/restore.log"
    cat "$TX_DIR/pane-sessions.tsv" 2>/dev/null || true
    echo "FAIL(transaction/registry-lock-timeout): delayed child published after lock release"
    exit 1
  }
  assert_transaction_preserved registry-lock-timeout
  stop_transaction_child
); then deadline_failures=$((deadline_failures + 1)); fi

# Post-binding failure is terminal without being success. The durable row
# remains for SessionStart replacement, safe-shell settlement releases the
# lock promptly, and a later saver skips solely because the guard persists.
prepare_transaction_case bound-failure 5
start_ms=$(date +%s%3N)
start_transaction_restore bound-failure
wait "$TX_PARENT_PID" || true
elapsed=$(( $(date +%s%3N) - start_ms ))
[ "$elapsed" -lt 3000 ] || {
  echo "FAIL(transaction/bound-failure): terminal safe shell timed out"
  exit 1
}
[ -f "$TX_GENERATION/pane-2.bootstrap-failed" ] \
  && [ -f "$TX_CONTROL/safe-ready" ] || {
  cat "$TX_CONTROL/restore.log"
  echo "FAIL(transaction/bound-failure): safe-shell settlement missing"
  exit 1
}
grep -qP "^202\\tcodex\\t$tx_sid\\t/tmp\\t[0-9]+$" \
  "$TX_DIR/pane-sessions.tsv" || {
  cat "$TX_DIR/pane-sessions.tsv" 2>/dev/null || true
  echo "FAIL(transaction/bound-failure): durable registry row was deleted"
  exit 1
}
assert_transaction_preserved bound-failure
TX_CALLER=saver bash "$save_bin"
[ ! -e "$TX_CONTROL/saver-ls-calls" ] || {
  echo "FAIL(transaction/bound-failure): saver ignored retained guard"
  exit 1
}
stop_transaction_child

# --- Phase P: correction seams for transaction durability ---------
# Cases are independent so one missing guarantee does not hide the rest.
# Every injected failure has a live negative control: prepare_transaction_case
# completes publication first, or the same primitive reruns uninjected.
correction_failures=0

if ! (
  guard_case="$PWD/guard-before-cleanup"
  mkdir -p "$guard_case/cache/kitty-session" "$guard_case/state/claude"
  jq -n '[{tabs: [{layout: "splits", windows: [{
    id: 1, cwd: "/tmp", title: "guard timing",
    cmdline: ["/bin/sh"],
    foreground_processes: [{cmdline: ["/bin/sh"]}]
  }]}]}]' > "$guard_case/cache/kitty-session/snapshot.json"
  printf 'prior exact session\n' > "$guard_case/cache/kitty-session/last.session"
  printf 'prior typed row\n' > "$guard_case/cache/kitty-session/pane-sessions.tsv"
  printf 'prior executable stub\n' > "$guard_case/stub"
  [ ! -e "$guard_case/state/claude/kitty-restore/restore-incomplete" ] \
    && [ ! -e "$guard_case/guard-visible" ] || exit 1

  env XDG_CACHE_HOME="$guard_case/cache" \
    XDG_STATE_HOME="$guard_case/state" \
    KITTY_STUB_PATH="$guard_case/stub" \
    KITTY_RESTORE_TEST=1 KITTY_RESTORE_TIMEOUT_SECONDS=0.05 \
    KITTY_RESTORE_TEST_PAUSE_AFTER_GUARD="$guard_case/guard-visible" \
    @underTest@/bin/kitty > "$guard_case/wrapper.out" \
      2> "$guard_case/wrapper.err" &
  wrapper_pid=$!
  for _attempt in $(seq 1 100); do
    [ -e "$guard_case/guard-visible" ] && break
    kill -0 "$wrapper_pid" 2>/dev/null || break
    sleep 0.01
  done
  if [ ! -e "$guard_case/guard-visible" ]; then
    kill "$wrapper_pid" 2>/dev/null || true
    wait "$wrapper_pid" 2>/dev/null || true
    echo "FAIL(correction/guard-timing): no guard-visible pause before cleanup"
    exit 1
  fi
  guard="$guard_case/state/claude/kitty-restore/restore-incomplete"
  [ "$(cat "$guard_case/cache/kitty-session/pane-sessions.tsv")" \
      = 'prior typed row' ] \
    && [ "$(cat "$guard_case/stub")" = 'prior executable stub' ] || {
    echo "FAIL(correction/guard-timing): cleanup preceded durable guard"
    exit 1
  }
  token=$(jq -er '.generation | select(test("^generation-[0-9a-f]{32}$"))' \
    "$guard")
  [ "$(jq -r .stage "$guard")" = planned ] || {
    echo "FAIL(correction/guard-timing): initial guard stage was not planned"
    exit 1
  }
  : > "$guard_case/guard-visible.release"
  wait "$wrapper_pid" 2>/dev/null || true
  for _attempt in $(seq 1 100); do
    [ -s "$guard_case/state/claude/kitty-restore/current" ] && break
    sleep 0.01
  done
  [ "$(cat "$guard_case/state/claude/kitty-restore/current")" = "$token" ] \
    && [ "$(jq -r .generation "$guard")" = "$token" ] || {
    cat "$guard_case/wrapper.err" 2>/dev/null || true
    echo "FAIL(correction/guard-timing): planned token did not flow into publication"
    exit 1
  }
); then correction_failures=$((correction_failures + 1)); fi

if ! (
  fsync_case="$PWD/fsync-failure"
  mkdir -p "$fsync_case/cache/kitty-session" "$fsync_case/state"
  printf 'snapshot sentinel\n' > "$fsync_case/cache/kitty-session/snapshot.json"
  set +e
  KITTY_RESTORE_TEST=1 \
    KITTY_RESTORE_TEST_FAIL_DIR_FSYNC='write:restore-incomplete' \
    XDG_CACHE_HOME="$fsync_case/cache" XDG_STATE_HOME="$fsync_case/state" \
    kitty-restore-session --begin-restore \
      > "$fsync_case/token" 2> "$fsync_case/fail.err"
  fail_rc=$?
  set -e
  [ "$fail_rc" -ne 0 ] \
    && grep -qF 'injected directory fsync failure' "$fsync_case/fail.err" \
    && [ -f "$fsync_case/state/claude/kitty-restore/restore-incomplete" ] \
    && grep -qxF 'snapshot sentinel' \
      "$fsync_case/cache/kitty-session/snapshot.json" || {
    cat "$fsync_case/fail.err" 2>/dev/null || true
    echo "FAIL(correction/fsync): atomic replacement ignored directory fsync failure"
    exit 1
  }
  token=$(KITTY_RESTORE_TEST=1 XDG_CACHE_HOME="$fsync_case/cache" \
    XDG_STATE_HOME="$fsync_case/state" \
    kitty-restore-session --begin-restore)
  [ "$(jq -r .generation \
      "$fsync_case/state/claude/kitty-restore/restore-incomplete")" \
      = "$token" ] || {
    echo "FAIL(correction/fsync): uninjected begin-restore control failed"
    exit 1
  }
); then correction_failures=$((correction_failures + 1)); fi

if ! (
  prepare_transaction_case delivery-fsync 5
  export KITTY_RESTORE_TEST_FAIL_DIR_FSYNC=draft-claim
  start_transaction_restore normal
  wait "$TX_PARENT_PID" || true
  unset KITTY_RESTORE_TEST_FAIL_DIR_FSYNC
  [ -f "$TX_GENERATION/pane-2.md.sending" ] \
    && [ ! -e "$TX_GENERATION/pane-2.md.pending" ] \
    && [ -f "$TX_ROOT/restore-incomplete" ] \
    && grep -qF 'injected directory fsync failure' \
      "$TX_CONTROL/restore.log" || {
    cat "$TX_CONTROL/restore.log"
    echo "FAIL(correction/draft-fsync): failed claim was treated as durable"
    exit 1
  }
  old_note="$TX_GENERATION/pane-2.md"
  kitty-restore-session --emit-stub
  [ -f "$old_note.uncertain" ] \
    && [ ! -e "$old_note.sending" ] \
    && [ ! -e "$old_note.pending" ] || {
    echo "FAIL(correction/draft-fsync): stale claim was not reconciled terminally"
    exit 1
  }
  stop_transaction_child
); then correction_failures=$((correction_failures + 1)); fi

if ! (
  # The immediately preceding post-bound case is the uninjected success
  # control: it durably removed its guard only after exact settlement.
  prepare_transaction_case guard-clear 5
  export KITTY_RESTORE_TEST_FAIL_DIR_FSYNC=guard-clear
  start_transaction_restore normal
  wait "$TX_PARENT_PID" || true
  unset KITTY_RESTORE_TEST_FAIL_DIR_FSYNC
  [ -f "$TX_ROOT/restore-incomplete" ] \
    && grep -Fq "generation=$TX_TOKEN ordinal=0 stage=guard-removal" \
      "$TX_CONTROL/restore.log" || {
    cat "$TX_CONTROL/restore.log"
    echo "FAIL(correction/guard-clear): failed clear lost the incomplete guard"
    exit 1
  }
  stop_transaction_child
); then correction_failures=$((correction_failures + 1)); fi

if ! (
  # If directory fsync and restoration of the primary guard both fail,
  # the pre-durable clearing marker is the only saver-visible barrier.
  # A later guarded completion reconciles the fixed marker set and is the
  # negative control: saving becomes possible again without accumulation.
  prepare_transaction_case guard-clear-dual 5
  export KITTY_RESTORE_TEST_FAIL_DIR_FSYNC=guard-clear
  export KITTY_RESTORE_TEST_FAIL_GUARD_RESTORE=1
  start_transaction_restore normal
  wait "$TX_PARENT_PID" || true
  unset KITTY_RESTORE_TEST_FAIL_DIR_FSYNC
  unset KITTY_RESTORE_TEST_FAIL_GUARD_RESTORE
  [ ! -e "$TX_ROOT/restore-incomplete" ] \
    && [ -f "$TX_ROOT/restore-clearing" ] \
    && grep -Fq 'injected primary guard restoration failure' \
      "$TX_CONTROL/restore.log" || {
    cat "$TX_CONTROL/restore.log"
    echo "FAIL(correction/guard-clear-dual): dual failure lost its fallback barrier"
    exit 1
  }
  TX_CALLER=saver bash "$save_bin"
  [ ! -e "$TX_CONTROL/saver-ls-calls" ] || {
    echo "FAIL(correction/guard-clear-dual): saver ignored fallback barrier"
    exit 1
  }
  next_token=$(kitty-restore-session --begin-restore)
  kitty-restore-session --cancel-restore "$next_token"
  marker_count=$(find "$TX_ROOT" -maxdepth 1 -name 'restore-*' | wc -l)
  [ "$marker_count" -le 2 ] || {
    find "$TX_ROOT" -maxdepth 1 -name 'restore-*' -print
    echo "FAIL(correction/guard-clear-dual): restore markers accumulated"
    exit 1
  }
  TX_CALLER=saver bash "$save_bin"
  [ -s "$TX_CONTROL/saver-ls-calls" ] || {
    echo "FAIL(correction/guard-clear-dual): successful completion kept saver blocked"
    exit 1
  }
  stop_transaction_child
); then correction_failures=$((correction_failures + 1)); fi

if ! (
  # Completion is not published until restore-complete itself is durable.
  # _write_atomic replaces its destination before syncing the directory,
  # so this injection exercises the dangerous visible-but-unsynced state.
  prepare_transaction_case completion-fsync 5
  : > "$TX_CONTROL/saver-ls-calls"
  export KITTY_RESTORE_TEST_FAIL_DIR_FSYNC=write:restore-complete
  export KITTY_RESTORE_TEST_FAIL_COMPLETION_CLEANUP=1
  start_transaction_restore normal
  set +e
  wait "$TX_PARENT_PID"
  completion_rc=$?
  set -e
  unset KITTY_RESTORE_TEST_FAIL_DIR_FSYNC
  unset KITTY_RESTORE_TEST_FAIL_COMPLETION_CLEANUP
  completion_failures=0
  [ "$completion_rc" -ne 0 ] \
    && [ -f "$TX_ROOT/restore-clearing" ] \
    && grep -Fq 'injected directory fsync failure for write:restore-complete' \
      "$TX_CONTROL/restore.log" \
    && grep -Fq 'injected completion receipt cleanup failure' \
      "$TX_CONTROL/restore.log" || {
    cat "$TX_CONTROL/restore.log"
    echo "FAIL(correction/completion-fsync): injected completion failure was treated as success"
    completion_failures=$((completion_failures + 1))
  }
  TX_CALLER=saver bash "$save_bin" || true
  [ ! -s "$TX_CONTROL/saver-ls-calls" ] \
    && [ "$TX_BEFORE" = "$(sha256sum \
      "$TX_DIR/snapshot.json" "$TX_DIR/last.session")" ] || {
    echo "FAIL(correction/completion-fsync): saver discovered or published after failed completion"
    completion_failures=$((completion_failures + 1))
  }

  # The next planned restore publishes its primary barrier before
  # reconciling both fixed names. Its successful cancellation is the
  # negative control: the bounded completion state permits saving again.
  next_token=$(kitty-restore-session --begin-restore)
  [ "$(jq -r .generation "$TX_ROOT/restore-incomplete")" \
      = "$next_token" ] \
    && [ ! -e "$TX_ROOT/restore-clearing" ] \
    && [ ! -e "$TX_ROOT/restore-complete" ] || {
    echo "FAIL(correction/completion-fsync): next begin did not reconcile fixed markers"
    completion_failures=$((completion_failures + 1))
  }
  kitty-restore-session --cancel-restore "$next_token"
  marker_count=$(find "$TX_ROOT" -maxdepth 1 -name 'restore-*' | wc -l)
  [ "$marker_count" -le 2 ] || {
    find "$TX_ROOT" -maxdepth 1 -name 'restore-*' -print
    echo "FAIL(correction/completion-fsync): restore markers accumulated"
    completion_failures=$((completion_failures + 1))
  }
  : > "$TX_CONTROL/saver-ls-calls"
  TX_CALLER=saver bash "$save_bin"
  [ -s "$TX_CONTROL/saver-ls-calls" ] || {
    echo "FAIL(correction/completion-fsync): successful recovery kept saver blocked"
    completion_failures=$((completion_failures + 1))
  }
  stop_transaction_child
  [ "$completion_failures" -eq 0 ]
); then correction_failures=$((correction_failures + 1)); fi

if ! (
  prepare_transaction_case publication-abort 5
  old_token="$TX_TOKEN"
  old_hashes=$(transaction_hashes)
  rm -f "$KITTY_STUB_PATH"
  set +e
  KITTY_RESTORE_TEST_FAIL_PUBLICATION=reconcile \
    kitty-restore-session --emit-stub \
      > "$TX_CONTROL/publish.out" 2> "$TX_CONTROL/publish.err"
  publish_rc=$?
  set -e
  [ "$publish_rc" -ne 0 ] \
    && grep -qF 'injected publication reconciliation failure' \
      "$TX_CONTROL/publish.err" \
    && [ ! -e "$KITTY_STUB_PATH" ] \
    && [ "$(cat "$TX_ROOT/current")" = "$old_token" ] \
    && [ "$(transaction_hashes)" = "$old_hashes" ] \
    && [ -f "$TX_ROOT/restore-incomplete" ] || {
    cat "$TX_CONTROL/publish.err" 2>/dev/null || true
    echo "FAIL(correction/publication): cleanup failure proceeded into publication/stub"
    exit 1
  }
  planned_token=$(jq -r .generation "$TX_ROOT/restore-incomplete")
  : > "$TX_CONTROL/ls-calls"
  before_failed_restore_ls=$(wc -l < "$TX_CONTROL/ls-calls")
  set +e
  kitty-restore-session > "$TX_CONTROL/old-current.out" \
    2> "$TX_CONTROL/old-current.err"
  old_current_rc=$?
  set -e
  [ "$old_current_rc" -ne 0 ] \
    && [ "$planned_token" != "$old_token" ] \
    && [ "$(wc -l < "$TX_CONTROL/ls-calls")" \
      -eq "$before_failed_restore_ls" ] \
    && [ "$(jq -r .generation "$TX_ROOT/restore-incomplete")" \
      = "$planned_token" ] || {
    cat "$TX_CONTROL/old-current.err" 2>/dev/null || true
    echo "FAIL(correction/publication): failed generation fell through old current"
    exit 1
  }
  stop_transaction_child
); then correction_failures=$((correction_failures + 1)); fi

if ! (
  prepare_transaction_case disappear-after-preflight 5
  start_transaction_restore disappear-after-preflight
  wait "$TX_PARENT_PID" || true
  [ -f "$TX_CONTROL/send-zero-after-disappear" ] \
    && [ "$(wc -l < "$TX_CONTROL/send-calls")" -eq 1 ] \
    && [ ! -e "$TX_CONTROL/draft-bytes" ] \
    && [ -f "$TX_GENERATION/pane-2.md.uncertain" ] \
    && [ ! -e "$TX_GENERATION/pane-2.md.pending" ] \
    && [ ! -e "$TX_GENERATION/pane-2.md.sending" ] \
    && grep -qP "^202\\tcodex\\t$tx_sid\\t/tmp\\t[0-9]+$" \
      "$TX_DIR/pane-sessions.tsv" || {
    cat "$TX_CONTROL/restore.log"
    echo "FAIL(correction/disappeared-send): attempted send was not terminally uncertain"
    exit 1
  }
  # Terminal uncertainty is the negative control for automatic retry:
  # even another complete parent restore cannot cross the send boundary.
  stop_transaction_child
  printf '{"generation":"%s","stage":"launching"}\n' "$TX_TOKEN" \
    > "$TX_ROOT/restore-incomplete"
  chmod 600 "$TX_ROOT/restore-incomplete"
  before_second_ls=$(wc -l < "$TX_CONTROL/ls-calls")
  start_transaction_restore disappear-after-preflight
  wait "$TX_PARENT_PID" || true
  [ "$(wc -l < "$TX_CONTROL/ls-calls")" -gt "$before_second_ls" ] \
    && [ "$(wc -l < "$TX_CONTROL/send-calls")" -eq 1 ] \
    && grep -qP "^202\\tcodex\\t$tx_sid\\t/tmp\\t[0-9]+$" \
      "$TX_DIR/pane-sessions.tsv" || {
    echo "FAIL(correction/disappeared-send): uncertain draft was sent twice"
    exit 1
  }
  stop_transaction_child
); then correction_failures=$((correction_failures + 1)); fi

total_failures=$((deadline_failures + correction_failures))
[ "$total_failures" -eq 0 ] || {
  echo "FAIL(correction): $total_failures deadline/durability seam(s) failed"
  exit 1
}

echo "ok: single-line stub, pane-0 notice intact, grid dispatch and"
echo "    session convert count real panes only, snapshot rotation"
echo "    survives a relaunch burst, reflow is a true no-op on a"
echo "    canonical layout and rebuilds every other shape"
touch $out
