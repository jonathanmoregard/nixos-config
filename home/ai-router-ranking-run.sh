LOG_DIR="$HOME/.local/share/ai-router"
STATE_DIR="$HOME/.local/state/ai-router"
NOTES_DIR="$HOME/.local/state/claude-tasks/dot-claude"
SCRIPT="$HOME/.claude/tools/ai-router/update_ranking.py"
RUNLOG="$LOG_DIR/ranking.log"
OUTCOME="$STATE_DIR/ranking.last-run.json"

# The state dir is shared with the router CLI (contract: create on
# demand, mode 0700 — it holds quota snapshots and job transcripts).
# NOTES_DIR is where the updater appends its pending_for_human
# entry; creating it here means a fresh host's first run cannot
# fail on a missing parent directory instead of on real evidence.
mkdir -p "$LOG_DIR" "$NOTES_DIR" "$STATE_DIR"
chmod 0700 "$STATE_DIR"

@rotateFragment@

STARTED_AT="$(date -Iseconds)"

# Atomic outcome write: tmp file + rename, so a SessionStart hook
# reading concurrently never sees a torn document. Arguments are
# JSON literals (null / "2026-…" / 0 / true), never free text.
write_outcome() {
  printf '{"unit":"ai-router-ranking","started_at":"%s","finished_at":%s,"exit_code":%s,"skipped":%s}\n' \
    "$STARTED_AT" "$1" "$2" "$3" > "$OUTCOME.tmp"
  mv -f -- "$OUTCOME.tmp" "$OUTCOME"
}

# BEFORE the run: an in-progress marker. If the wrapper is killed
# this is what the hook finds, which is itself the signal.
write_outcome null null false

if [ ! -f "$SCRIPT" ]; then
  echo "$(date -Iseconds): updater not found at $SCRIPT, skipping" >> "$RUNLOG"
  write_outcome "\"$(date -Iseconds)\"" 0 true
  exit 0
fi

# `cmd || rc=$?` keeps the real exit status under `set -e`. NOT
# `if ! cmd; then rc=$?` — bash zeroes $? after the negation (PR #67
# incident: a hook lost timeout-vs-failure distinction that way).
rc=0
@python3@/bin/python3 "$SCRIPT" \
  --pending "$NOTES_DIR/pending_for_human.md" >> "$RUNLOG" 2>&1 || rc=$?
write_outcome "\"$(date -Iseconds)\"" "$rc" false
exit "$rc"
