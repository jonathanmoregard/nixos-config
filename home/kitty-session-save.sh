set -euo pipefail

dir="${XDG_CACHE_HOME:-$HOME/.cache}/kitty-session"
# 0700, not the umask default: this directory holds the user's
# cwds, window titles, argv and claude session ids, and nothing
# in it is anyone else's business. `install -d` also fixes a
# directory an older generation created 0755.
install -d -m 700 "$dir"

# Autosave and cold restore share one transaction boundary. Refuse
# nonblockingly before socket discovery: a timer tick during restore is
# expected and the next tick will retry after the lock is released.
exec 8>"$dir/restore.lock"
if ! flock -n -x 8; then
  exit 0
fi
restore_root="${XDG_STATE_HOME:-$HOME/.local/state}/claude/kitty-restore"
if [ -e "$restore_root/restore-incomplete" ] \
    || [ -L "$restore_root/restore-incomplete" ]; then
  exit 0
fi
clearing="$restore_root/restore-clearing"
complete="$restore_root/restore-complete"
# Clearing is pre-durable and authoritative. A matching completion name
# may already be visible when its directory fsync reports failure, so no
# completion receipt can override a clearing marker that still exists.
if [ -e "$clearing" ] || [ -L "$clearing" ]; then
  exit 0
fi
if [ -e "$complete" ] || [ -L "$complete" ]; then
  if [ ! -f "$complete" ] || [ -L "$complete" ]; then
    exit 0
  fi
  complete_token="$(cat "$complete")"
  if [[ ! "$complete_token" =~ ^generation-[0-9a-f]{32}$ ]]; then
    exit 0
  fi
fi

# Discover live kitty socket. kitty appends `-{pid}` to the
# configured listen_on path on every launch (not only under `-1`),
# so glob and pick the first live socket file.
sock=""
if [ -n "${KITTY_LISTEN_ON:-}" ]; then
  sock="$KITTY_LISTEN_ON"
else
  shopt -s nullglob
  for f in /tmp/kitty.sock-*; do
    [ -S "$f" ] || continue
    sock="unix:$f"
    break
  done
fi

# Skip silently if no kitty is running / not listening.
[ -z "$sock" ] && exit 0
if ! json="$(kitty @ --to "$sock" ls 2>/dev/null)"; then
  exit 0
fi
[ -z "$json" ] && exit 0

# Enrich with exact per-pane Claude/Codex identities before persisting.
# Exit codes from kitty-session-enrich:
#   0  — fully enriched, snapshot safe to commit
#   2  — partial or duplicate agent identity; preserve the prior
#        good snapshot rather than risk two panes resuming one id.
#   any other non-zero — enricher crashed; preserve prior good
#        AND fail the unit, see the surfacing rule below.
#
# Surfacing rule for every gate below, stated once. Two of these
# exit codes are DESIGNED outcomes of a guard doing its job: they
# happen on an ordinary day and must stay silent, because the
# timer fires every 60s and a guard that logs is a guard that
# gets muted. Every OTHER non-zero is a crash, and the failure it
# produces is invisible without help: snapshots simply stop
# updating, forever, and nobody finds out until the next kitty
# crash restores state from whenever the breakage began.
#
# So an unexpected rc is written to stderr and PROPAGATED, which
# puts kitty-session-save into `systemctl --user --failed`.
# Deliberately not a desktop notification: at one tick a minute a
# persistent fault would be unusable as a popup, and the failed
# unit is already the place a user looks for "is anything
# broken". journald collapses the repeats.
set +e
printf '%s\n' "$json" | kitty-session-enrich > "$dir/candidate.json.tmp"
enrich_rc=$?
set -e
if [ "$enrich_rc" -eq 2 ]; then
  rm -f "$dir/candidate.json.tmp"
  exit 0
fi
if [ "$enrich_rc" -ne 0 ]; then
  rm -f "$dir/candidate.json.tmp"
  echo "kitty-session-save: kitty-session-enrich exited" \
       "$enrich_rc (expected 0, or 2 for the partial-snapshot" \
       "guard); snapshot.json is NOT being updated" >&2
  exit "$enrich_rc"
fi

# Retention gate. kitty-session-commit decides whether the
# candidate may replace snapshot.json and keeps a bounded history
# of the good ones (thresholds and their rationale live in
# home/kitty.nix). Exit codes:
#   0  — committed; last.session is regenerated to match.
#   3  — refused, prior good snapshot preserved. NOT an error: it
#        is the guard doing its job, and last.session must stay in
#        step with the snapshot it was rendered from.
#   any other non-zero — commit crashed; leave everything alone
#        AND fail the unit, see the surfacing rule above.
#
# This is a SECOND gate, not a replacement for the enricher's:
# rc 2 above (partial/duplicate agent identity) still short-circuits.
set +e
kitty-session-commit "$dir" < "$dir/candidate.json.tmp"
commit_rc=$?
set -e
rm -f "$dir/candidate.json.tmp"
case "$commit_rc" in
  0)
    kitty-session-convert < "$dir/snapshot.json" \
      > "$dir/last.session.tmp"
    mv "$dir/last.session.tmp" "$dir/last.session"
    ;;
  3)
    # The collapse guard refused. Designed, and silent by
    # design — see the surfacing rule above.
    ;;
  *)
    echo "kitty-session-save: kitty-session-commit exited" \
         "$commit_rc (expected 0, or 3 for the collapse guard);" \
         "snapshot.json is NOT being updated" >&2
    exit "$commit_rc"
    ;;
esac
