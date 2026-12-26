set -euo pipefail

dir="${XDG_CACHE_HOME:-$HOME/.cache}/kitty-session"
# 0700: it holds cwds, window titles, argv and claude session ids.
# `install -d` also tightens an existing 0755 directory.
install -d -m 700 "$dir"

# Autosave and cold restore share this lock. Non-blocking: a tick during a
# restore exits and the next tick retries.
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

# kitty appends `-{pid}` to listen_on on every launch, so glob and pick the
# first live socket.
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

[ -z "$sock" ] && exit 0
if ! json="$(kitty @ --to "$sock" ls 2>/dev/null)"; then
  exit 0
fi
[ -z "$json" ] && exit 0

# rc 2 = partial or duplicate agent identity: keep the prior snapshot rather
# than let two panes resume one id. The designed refusals stay silent, as the
# timer fires every minute and a guard that logs gets muted; any other rc goes
# to stderr and fails the unit, or snapshots would silently stop updating.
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

# rc 3 = refused: the prior snapshot and its last.session stay. Thresholds are
# in home/kitty.nix.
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
    # The collapse guard refused: silent by design.
    ;;
  *)
    echo "kitty-session-save: kitty-session-commit exited" \
         "$commit_rc (expected 0, or 3 for the collapse guard);" \
         "snapshot.json is NOT being updated" >&2
    exit "$commit_rc"
    ;;
esac
