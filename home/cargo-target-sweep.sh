set -uo pipefail
# writeShellApplication's preamble sets errexit, which `set -uo pipefail` does
# not clear. One bad directory must not end the sweep, and every failure is
# logged, so errexit is off.
set +e

MAX_AGE_DAYS=@maxAgeDays@
PRUNE_AGE_DAYS=@pruneAgeDays@
DRY_RUN=${CARGO_TARGET_SWEEP_DRY_RUN:-0}
ROOTS=(@rootsStr@)

# Belt for the cargo metadata check (6), which is what enforces the target dir:
# a stray value would aim every clean elsewhere.
unset CARGO_TARGET_DIR CARGO_BUILD_TARGET_DIR

log() { printf '%s\n' "$*"; }
keep() { log "KEEP   $2 — $1"; }
# Counted so the unit can fail: the last command is a log line, so a failed
# detach or clean would otherwise report success.
failures=0
fail() { log "FAIL   $*"; failures=$((failures + 1)); }

LOCK_NAME=.klaffat-cargo.lock
release_lock() {
  if [ -n "${lockfd:-}" ]; then
    exec {lockfd}>&-
    lockfd=""
  fi
  return 0
}

# Liveness comes entirely from /proc; if it is unreadable, refuse.
if [ ! -r /proc/self/maps ] || [ ! -L /proc/self/cwd ]; then
  log "ABORT  /proc is not readable — cannot verify liveness; refusing to sweep"
  exit 1
fi

# Fresh liveness scan of one directory: cwd, open fds and mapped files of every
# process. Returns 0 when something live is inside. One process per scan, so the
# gap between check and act stays small.
#
# The lock file is excluded: holding only that fd is what a waiting lane looks
# like, and lock_waiters handles it. Other users' processes are unreadable and
# not seen; the swept trees are the user's own.
#
# The signal is output, never exit status: find and gawk exit non-zero on EACCES
# for other users' entries even after a match. Paths are compared as strings,
# never as patterns (`-lname "$dir/*"` is a glob), and maps' path is the rest of
# the line after five fields, since $6 truncates at a space.
is_live() {
  local dir=$1 lock="$1/$LOCK_NAME" hit
  hit=$(find /proc/[0-9]*/cwd /proc/[0-9]*/fd -maxdepth 1 -type l -printf '%l\n' 2>/dev/null \
          | awk -v d="$dir" -v lk="$lock" \
              '$0 != lk && ($0 == d || index($0, d "/") == 1) { print "hit"; exit }')
  [ -n "$hit" ] && return 0
  # Mapped files count on their own: rustc maps .rlib/.so without a
  # conventional fd. gawk treats an unopenable input as fatal and skips the
  # files after it, so unreadable maps are skipped explicitly.
  hit=$(awk -v d="$dir/" -v lk="$lock" \
          'BEGINFILE { if (ERRNO != "") nextfile }
           { p = $0; if (!sub(/^[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+ +/, "", p)) next }
           p != lk && index(p, d) == 1 { print "hit"; exit }' \
          /proc/[0-9]*/maps 2>/dev/null)
  [ -n "$hit" ] && return 0
  return 1
}

# Does a process other than this sweep hold lock file $1 open? With our flock
# held, that is a lane blocked in flock(): with-cargo-lock opens, then waits.
# The subshell closes its inherited lock fd first; the main shell's fd is
# excluded by pid.
lock_waiters() {
  local lock=$1 hit
  [ -e "$lock" ] || return 1
  hit=$(
    if [ -n "${lockfd:-}" ]; then exec {lockfd}>&-; fi
    find /proc/[0-9]*/fd -maxdepth 1 -type l -printf '%h %l\n' 2>/dev/null \
      | awk -v lk="$lock" -v me="/proc/$$/fd" '
          { sp = index($0, " ") }
          substr($0, sp + 1) == lk && substr($0, 1, sp - 1) != me { print "hit"; exit }'
  )
  [ -n "$hit" ]
}

# Prints active, stale, empty or unreadable. find cannot descend into an
# unreadable subdirectory, so a fresh file there is invisible; an incomplete
# walk never counts as stale.
staleness() {
  local dir=$1 err hit
  err=$(mktemp) || { printf 'unreadable\n'; return; }
  hit=$(find "$dir" -mindepth 1 ! -name "$LOCK_NAME" \
          -newermt "@$cutoff" -print -quit 2>"$err")
  if [ -s "$err" ]; then
    rm -f "$err"
    printf 'unreadable\n'
    return
  fi
  rm -f "$err"
  if [ -n "$hit" ]; then
    printf 'active\n'
  elif [ -z "$(find "$dir" -mindepth 1 ! -name "$LOCK_NAME" -print -quit 2>/dev/null)" ]; then
    printf 'empty\n'
  else
    printf 'stale\n'
  fi
}

log "cargo-target-sweep: max-age ${MAX_AGE_DAYS}d; prune-age ${PRUNE_AGE_DAYS}d; dry-run=$DRY_RUN"

now=$(date +%s)
cutoff=$(date -d "-${MAX_AGE_DAYS} days" +%s)
cleaned=0 pruned=0 kept=0 adopted=0 freed_mb=0

for root in "${ROOTS[@]}"; do
  [ -d "$root" ] || continue
  root_real=$(readlink -f "$root") || continue

  # ADOPT: detached dirs left by a sweep that died mid-clean, only once the
  # detaching pid is gone. Every skip is logged and counted: such a dir is often
  # many GB.
  while IFS= read -r orphan; do
    [ -n "$orphan" ] || continue
    opid=${orphan##*.sweeping.}
    case "$opid" in
      '' | *[!0-9]*)
        keep "unrecognised detached-dir suffix — not this sweep's naming" "$orphan"
        kept=$((kept + 1)); continue ;;
    esac
    # A live pid is not proof of a live sweep: pids are reused. Only a
    # process that IS a cargo-target-sweep owns the dir. An unreadable
    # cmdline proves nothing either way, so it keeps (fail closed).
    if [ -d "/proc/$opid" ]; then
      if ! ocmd=$(tr '\0' ' ' < "/proc/$opid/cmdline" 2>/dev/null) \
         || [[ "$ocmd" == *cargo-target-sweep* ]]; then
        keep "detached by a sweep that is still running (pid $opid)" "$orphan"
        kept=$((kept + 1)); continue
      fi
      log "REUSED pid $opid is alive but is not a sweep — treating $orphan as orphaned"
    fi
    omanifest=$(dirname "$orphan")/Cargo.toml
    if [ ! -f "$omanifest" ]; then
      keep "no Cargo.toml beside it — nothing to clean it through" "$orphan"
      kept=$((kept + 1)); continue
    fi
    # Lanes only resolve `target`, so nothing should be inside a detached dir,
    # but an orphaned child of the dead sweep could be.
    if is_live "$orphan" || lock_waiters "$orphan/$LOCK_NAME"; then
      keep "LIVE — a process is using this detached dir" "$orphan"
      kept=$((kept + 1)); continue
    fi
    if [ "$DRY_RUN" = 1 ]; then
      log "WOULD-ADOPT $orphan"
    elif CARGO_TARGET_DIR="$orphan" cargo clean --manifest-path "$omanifest" >/dev/null 2>&1; then
      log "ADOPT  $orphan (left by dead pid $opid)"
      adopted=$((adopted + 1))
    else
      fail "could not clean detached $orphan — it stays until this succeeds"
    fi
  done < <(find "$root" -mindepth 2 -maxdepth 2 -type d -name 'target.sweeping.*' 2>/dev/null)

  while IFS= read -r target; do
    [ -n "$target" ] || continue

    # (1) shape, and still inside the root after symlink resolution
    real=$(readlink -f "$target" 2>/dev/null) || { keep "unresolvable" "$target"; kept=$((kept + 1)); continue; }
    case "$real" in
      "$root_real"/*/target) : ;;
      *) keep "outside root after symlink resolution" "$target"; kept=$((kept + 1)); continue ;;
    esac
    [ -d "$real" ] || { keep "not a directory" "$target"; kept=$((kept + 1)); continue; }

    # (2) a real Cargo target dir, not just one named `target`. Not CACHEDIR.TAG
    # alone: real target dirs often lack it, and the sweep would silently do
    # nothing. .rustc_info.json and a profile .fingerprint are reliable.
    if ! { grep -qs 'Signature: 8a477f597d28d172a0f0f2f52a2b2447' "$real/CACHEDIR.TAG" \
           || [ -f "$real/.rustc_info.json" ] \
           || [ -d "$real/debug/.fingerprint" ] \
           || [ -d "$real/release/.fingerprint" ]; }; then
      keep "no cargo marker (CACHEDIR.TAG/.rustc_info.json/.fingerprint) — not a cargo target dir" "$target"
      kept=$((kept + 1)); continue
    fi

    # (3) a manifest to hand the scoped tool
    wt=$(dirname "$real")
    man="$wt/Cargo.toml"
    [ -f "$man" ] || { keep "no Cargo.toml beside it" "$target"; kept=$((kept + 1)); continue; }

    # Age is the newest file anywhere in the tree: `cargo check` writes into
    # target/debug/deps/ and leaves debug/ and target/ untouched, and creating
    # the lock file bumps target/ itself. `-print -quit` stops at the first
    # recent file, so an active tree is cheap.
    case "$(staleness "$real")" in
      unreadable)
        keep "could not walk the whole tree (unreadable subdirectory) — staleness unprovable" "$target"
        kept=$((kept + 1)); continue ;;
      empty)
        keep "empty target dir — nothing to age" "$target"; kept=$((kept + 1)); continue ;;
      active) stale=0; age="" ;;
      *)
        stale=1
        mt=$(find "$real" -mindepth 1 ! -name "$LOCK_NAME" -printf '%T@\n' 2>/dev/null \
             | sort -n | tail -1 | cut -d. -f1)
        age=$(((now - ${mt:-$now}) / 86400)) ;;
    esac

    # (5) the per-worktree Cargo lock, non-blocking. A dry run never creates
    # the lock file (`>>` would, and bump the parent's mtime); an absent lock
    # file is held by nobody. The redirection is inside a group:
    # `exec {fd}>>f 2>/dev/null` has no command, so both redirections would
    # stick to the shell.
    lock="$real/$LOCK_NAME"
    lockfd=""
    if [ "$DRY_RUN" = 1 ]; then
      if [ -e "$lock" ]; then
        { exec {lockfd}<"$lock"; } 2>/dev/null \
          || { keep "cannot open cargo lock" "$target"; kept=$((kept + 1)); continue; }
      fi
    else
      { exec {lockfd}>>"$lock"; } 2>/dev/null \
        || { keep "cannot open cargo lock" "$target"; kept=$((kept + 1)); continue; }
    fi
    if [ -n "$lockfd" ] && ! flock -n "$lockfd"; then
      release_lock
      keep "cargo lock held by a running lane" "$target"; kept=$((kept + 1)); continue
    fi

    # (6) cargo must agree that this path is the manifest's target dir, asked
    # in the process and cwd that run the clean. CARGO_BUILD_TARGET_DIR and
    # `build.target-dir` in any .cargo/config.toml up the cwd (~/.cargo
    # included) redirect it too.
    resolved=$(cargo metadata --no-deps --offline --format-version 1 \
                 --manifest-path "$man" 2>/dev/null | jq -r '.target_directory // empty')
    if [ -z "$resolved" ]; then
      release_lock
      keep "cargo metadata could not resolve the manifest" "$target"; kept=$((kept + 1)); continue
    fi
    resolved_real=$(readlink -f "$resolved" 2>/dev/null)
    if [ "$resolved_real" != "$real" ]; then
      release_lock
      keep "cargo resolves this manifest's target dir to '$resolved' — refusing to aim a clean elsewhere" "$target"
      kept=$((kept + 1)); continue
    fi

    # Sizing walks the whole tree, so it runs before the rechecks below, never
    # between them and the act.
    sz=0
    if [ "$stale" = 1 ]; then
      sz=$(du -sm "$real" 2>/dev/null | cut -f1); sz=${sz:-0}
    fi

    # (7) staleness again, under the lock: a lane may have built since the first
    # verdict. It only ever downgrades.
    case "$(staleness "$real")" in
      active)
        if [ "$stale" = 1 ]; then
          log "RECHECK $target became active while it was being measured — pruning instead"
        fi
        stale=0 ;;
      unreadable)
        release_lock
        keep "became unwalkable while it was being measured" "$target"; kept=$((kept + 1)); continue ;;
      empty)
        release_lock
        keep "became empty while it was being measured" "$target"; kept=$((kept + 1)); continue ;;
      *) : ;;
    esac

    # (8) no lane waiting on the lock, then nothing live inside. is_live goes
    # last, so nothing but the act follows it.
    if [ -n "$lockfd" ] && lock_waiters "$lock"; then
      release_lock
      keep "a lane is waiting on its cargo lock" "$target"; kept=$((kept + 1)); continue
    fi
    if is_live "$real"; then
      release_lock
      keep "LIVE — a process is using it" "$target"; kept=$((kept + 1)); continue
    fi

    if [ "$stale" = 1 ]; then
      if [ "$DRY_RUN" = 1 ]; then
        log "WOULD-CLEAN ${sz}MB ${age}d $target"
      else
        # Detach first: `cargo clean` unlinks the lock file this sweep holds,
        # and a lane would take a new one at once. After the rename a lane
        # builds into a fresh target/.
        detached="$real.sweeping.$$"
        if ! mv "$real" "$detached" 2>/dev/null; then
          fail "could not detach $target"
          release_lock
          kept=$((kept + 1)); continue
        fi
        log "DETACH $target -> $detached"
        # (9) Ask again on the detached path: anything that opened files in
        # target/ before the rename moved with it, and anything later resolves
        # a fresh target/. Move back before releasing the lock; released
        # first, a woken waiter could recreate target/ and the move-back would
        # fail. Known limit: a rename landing between with-cargo-lock
        # resolving target/ and opening its lock fails that lane at startup,
        # safely.
        if is_live "$detached" || lock_waiters "$detached/$LOCK_NAME"; then
          if [ -e "$real" ]; then
            release_lock
            keep "LIVE after detach and target/ was recreated meanwhile — left at $detached; a later run adopts it once idle" "$target"
          elif mverr=$(mv -T "$detached" "$real" 2>&1); then
            release_lock
            keep "LIVE after detach — something started using it in the window; moved back" "$target"
          else
            release_lock
            fail "LIVE after detach and could not move $detached back to $target: $mverr"
          fi
          kept=$((kept + 1)); continue
        fi
        # The lock inode moved with the directory and guards nothing reachable.
        release_lock
        if CARGO_TARGET_DIR="$detached" cargo clean --manifest-path "$man" >/dev/null 2>&1; then
          log "CLEAN  ${sz}MB ${age}d $target"
          cleaned=$((cleaned + 1)); freed_mb=$((freed_mb + sz))
        else
          fail "cargo clean returned non-zero for detached $detached — the next run adopts it"
        fi
      fi
    else
      # still active: prune only the stale artifacts inside it
      if [ "$DRY_RUN" = 1 ]; then
        log "WOULD-PRUNE $target"
      else
        # cargo-sweep exits 0 on failure ("[WARN] Failed to remove",
        # "[ERROR] Failed to clean"), so any [ERROR] or "Failed to" line is a
        # failure; other [WARN]s are not.
        if sweep_out=$(cargo sweep --time "$PRUNE_AGE_DAYS" "$wt" 2>&1); then
          if grep -qE '^\[ERROR\]|Failed to' <<<"$sweep_out"; then
            fail "cargo sweep could not remove artifacts in $target: $(grep -m1 -E '^\[ERROR\]|Failed to' <<<"$sweep_out")"
          else
            log "PRUNE  $target"
            pruned=$((pruned + 1))
          fi
        else
          fail "cargo sweep exited non-zero for $target: $(tail -n1 <<<"$sweep_out")"
        fi
      fi
    fi

    release_lock
  done < <(find "$root" -mindepth 2 -maxdepth 2 -type d -name target 2>/dev/null)
done

log "cargo-target-sweep: cleaned=$cleaned (${freed_mb}MB) pruned=$pruned adopted=$adopted kept=$kept failed=$failures"
[ "$failures" -eq 0 ]
