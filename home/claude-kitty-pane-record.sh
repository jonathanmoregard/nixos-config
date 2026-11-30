      set -euo pipefail

      # Outside kitty → nothing to record.
      [ -n "${KITTY_WINDOW_ID:-}" ] || exit 0

      input=$(cat)
      session_id=$(printf '%s' "$input" | jq -r '.session_id // empty')
      cwd=$(printf '%s' "$input" | jq -r '.cwd // empty')
      transcript_path=$(
        printf '%s' "$input" | jq -r '.transcript_path // empty'
      )

      # Codex exposes no reliable "this is the interactive TUI" hook
      # variable: CODEX_THREAD_ID is absent from real SessionStart hook
      # processes, and `codex exec` fires the same event. Walk /proc to
      # find the owning codex argv and reject every known one-shot or
      # service subcommand. Unknown positional text remains valid because
      # a root Codex invocation accepts an arbitrary prompt.
      classify_codex_parent() {
        local pid="$PPID" parent comm arg skip image_values index
        local -a args=()
        while [[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ]; do
          args=()
          mapfile -d "" -t args < "/proc/$pid/cmdline" 2>/dev/null || true
          if [ "${#args[@]}" -gt 0 ]; then
            comm="${args[0]##*/}"
            if [ "$comm" = codex ]; then
              skip=0
              image_values=0
              index=1
              while [ "$index" -lt "${#args[@]}" ]; do
                arg="${args[$index]}"
                if [ "$skip" -eq 1 ]; then
                  skip=0
                  index=$((index + 1))
                  continue
                fi
                if [ "$image_values" -eq 1 ]; then
                  case "$arg" in
                    --)
                      printf '%s\n' interactive; return ;;
                    -*) image_values=0 ;;
                    *)
                      index=$((index + 1))
                      continue ;;
                  esac
                fi
                case "$arg" in
                  @codexOptionsWithValue@)
                    skip=1 ;;
                  @codexVariadicOptions@)
                    image_values=1 ;;
                  @codexVariadicInlinePatterns@) ;;
                  @codexNoninteractiveSubcommands@)
                    printf '%s\n' noninteractive; return ;;
                  resume|fork)
                    printf '%s\n' interactive; return ;;
                  --)
                    printf '%s\n' interactive; return ;;
                  -*) ;;
                  *)
                    # An arbitrary positional prompt is the root TUI.
                    printf '%s\n' interactive; return ;;
                esac
                index=$((index + 1))
              done
              printf '%s\n' interactive
              return
            fi
          fi
          parent=$(awk '/^PPid:/ { print $2; exit }' "/proc/$pid/status" 2>/dev/null || true)
          [ -n "$parent" ] || break
          pid="$parent"
        done
        printf '%s\n' none
      }

      codex_parent=$(classify_codex_parent)
      case "$codex_parent" in
        interactive)
          kind=codex
          # A codex-looking transcript path is an independent provenance
          # check: ancestry alone must not let an unrelated descendant
          # poison this pane's row.
          case "$transcript_path" in
            "$HOME"/.codex/sessions/*.jsonl|"$HOME"/.codex/archived_sessions/*.jsonl) ;;
            *) exit 0 ;;
          esac
          ;;
        noninteractive)
          exit 0
          ;;
        none)
          # Only the main interactive Claude Code session may write the
          # TSV. Nested SDK/print invocations inherit KITTY_WINDOW_ID.
          [ "${CLAUDE_CODE_ENTRYPOINT-cli}" = "cli" ] || exit 0
          kind=claude
          ;;
      esac

      # Reject malformed input — TSV consumers rely on UUID-shaped sids.
      case "$session_id" in
        [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
        *) exit 0 ;;
      esac
      # The registry is exactly one physical line per row. Python's
      # splitlines() recognizes more separators than LF; reject that full
      # alphabet plus tab before serialization.
      printf '%s' "$input" | jq -e '
        (.cwd | type == "string" and length > 0) and
        (.cwd | test("[\u0009-\u000d\u001c-\u001e\u0085\u2028\u2029]") | not)
      ' >/dev/null || exit 0
      # Reject window ids that would corrupt the TSV (tab is field sep).
      case "$KITTY_WINDOW_ID" in
        ''|*[!0-9]*) exit 0 ;;
      esac

      kitty-pane-registry-write \
        --window-id "$KITTY_WINDOW_ID" \
        --kind "$kind" \
        --session-id "$session_id" \
        --cwd "$cwd"

      # A restored Codex pane was already bound by the in-pane bootstrap.
      # Codex 0.146 may emit this hook only after the user's first input;
      # replacing the same row is harmless, but inserting a recovery draft
      # at that late point is not. The restore launcher owns delivery.
      if [ "$kind" = codex ] && [ -n "${KITTY_RESTORE_BOOTSTRAP:-}" ]; then
        exit 0
      fi

      # Manual recovery-context pickup. Restore puts a private note path
      # in this pane's environment; SessionStart waits until kitty confirms
      # this exact numeric window exists, then types one constant draft.
      # The draft references the env var rather than interpolating the path,
      # so paths cannot become TUI commands. Every failure is best-effort:
      # identity recording above remains successful and a pending marker is
      # retained when the target cannot be proven.
      deliver_restore_note() {
        local note="${KITTY_RESTORE_NOTE:-}"
        local sock="${KITTY_LISTEN_ON:-}"
        [ -n "$note" ] && [ -n "$sock" ] || return 0
        local state_base="${XDG_STATE_HOME:-$HOME/.local/state}"
        local expected="$state_base/claude/kitty-restore"
        local resolved expected_resolved generation generation_name
        local current pending sending uncertain ls_json send_rc
        resolved=$(realpath -m -- "$note" 2>/dev/null) || return 0
        expected_resolved=$(realpath -m -- "$expected" 2>/dev/null) || return 0
        generation=$(dirname -- "$resolved")
        [ "$(dirname -- "$generation")" = "$expected_resolved" ] || return 0
        generation_name=$(basename -- "$generation")
        [[ "$generation_name" =~ ^generation-[0-9a-f]{32}$ ]] || return 0
        current="$expected_resolved/current"
        [ -f "$current" ] && [ ! -L "$current" ] || return 0
        [ "$(cat -- "$current" 2>/dev/null)" = "$generation_name" ] || return 0
        [[ "$(basename -- "$resolved")" =~ ^pane-[0-9]+[.]md$ ]] || return 0
        [ -f "$resolved" ] && [ ! -L "$resolved" ] || return 0
        pending="$resolved.pending"
        [ -f "$pending" ] && [ ! -L "$pending" ] || return 0

        sync_marker_dir() {
          local directory="$1" event="$2"
          if [ "${KITTY_RESTORE_TEST:-}" = 1 ] \
              && [ "${KITTY_RESTORE_TEST_FAIL_DIR_FSYNC:-}" = "$event" ]; then
            echo "claude-kitty-pane-record: injected directory fsync failure for $event" >&2
            return 1
          fi
          python3 -c 'import os, sys
flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
fd = os.open(sys.argv[1], flags)
try:
    os.fsync(fd)
finally:
    os.close(fd)' "$directory"
        }

        rc() {
          if declare -F kitten >/dev/null; then
            kitten "$@"
          else
            timeout 3 kitten "$@"
          fi
        }
        if ! ls_json=$(rc @ --to "$sock" ls 2>/dev/null) ||
           ! printf '%s' "$ls_json" | jq -e \
             --argjson wid "$KITTY_WINDOW_ID" \
             '[.[].tabs[].windows[] | select(.id == $wid)] | length == 1' >/dev/null; then
          echo "claude-kitty-pane-record: restore-note target window $KITTY_WINDOW_ID not present; leaving marker pending" >&2
          return 0
        fi

        sending="$resolved.sending"
        uncertain="$resolved.uncertain"
        mv -- "$pending" "$sending" 2>/dev/null || return 0
        sync_marker_dir "$generation" draft-hook-claim || return 0
        if [ "${KITTY_RESTORE_TEST:-}" = 1 ] \
            && [ "${KITTY_RESTORE_TEST_FAIL_BEFORE_SEND:-}" = 1 ]; then
          if mv -- "$sending" "$pending" 2>/dev/null; then
            sync_marker_dir "$generation" draft-hook-rollback || true
          fi
          return 0
        fi
        # Literal by design: the TUI expands this environment-variable
        # reference when the user submits the prefilled draft.
        set +e
        # shellcheck disable=SC2016
        printf '%s' 'Read $KITTY_RESTORE_NOTE.' | \
          rc @ --to "$sock" send-text \
            --match "id:$KITTY_WINDOW_ID" --stdin >/dev/null 2>&1
        send_rc=$?
        set -e
        if [ "${KITTY_RESTORE_TEST:-}" = 1 ] \
            && [ "${KITTY_RESTORE_TEST_LEAVE_SENDING_AFTER_SEND:-}" = 1 ]; then
          return 0
        fi
        # Kitty has no acknowledgement boundary. Once invocation began,
        # success and failure are equally uncertain and neither may retry.
        if [ -e "$uncertain" ] || [ -L "$uncertain" ]; then
          if rm -f -- "$sending"; then
            sync_marker_dir "$generation" draft-hook-uncertain || true
          fi
        else
          if mv -- "$sending" "$uncertain" 2>/dev/null; then
            sync_marker_dir "$generation" draft-hook-uncertain || true
          fi
        fi
        if [ "$send_rc" -ne 0 ]; then
          echo "claude-kitty-pane-record: failed to send restore-note draft to window $KITTY_WINDOW_ID" >&2
        fi
        return 0
      }
      deliver_restore_note || true
