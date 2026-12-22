set -euo pipefail

export HOME=$TMPDIR/home
# Cargo needs a writable CARGO_HOME; the sandbox has no default one.
export CARGO_HOME=$TMPDIR/cargo
ROOT=$HOME/worktrees
mkdir -p "$ROOT" "$CARGO_HOME"

CARGO_TAG='Signature: 8a477f597d28d172a0f0f2f52a2b2447'

# A genuine cargo target dir: built by cargo, so it carries the
# .fingerprint metadata cargo-sweep needs and the deps/ layout that the
# age computation has to cope with.
mk_real() { # crate-name [dir-name] -> prints the worktree path
  local wt="$ROOT/${2:-$1}"
  mkdir -p "$wt/src"
  printf 'pub fn f() -> u32 { 1 }\n' > "$wt/src/lib.rs"
  printf '[package]\nname = "%s"\nversion = "0.1.0"\nedition = "2021"\n\n[lib]\npath = "src/lib.rs"\n' "$1" > "$wt/Cargo.toml"
  ( cd "$wt" && cargo build --offline ) > "$TMPDIR/build-$1.log" 2>&1 \
    || { echo "FATAL: cargo build failed for fixture $1"; cat "$TMPDIR/build-$1.log"; exit 1; }
  printf '%s\n' "$wt"
}

backdate() { # dir, days — the CONTENTS, not just the directory
  find "$1" -mindepth 1 -exec touch -d "$2 days ago" {} +
  touch -d "$2 days ago" "$1"
}

# Arm 8 plants an unreadable subdir, so `find` exits non-zero, which under
# errexit + pipefail would kill this harness. The unreadable subtree is
# invisible to both walks, so the comparison stays sound.
snapshot() { { find "$ROOT" -printf '%p|%T@|%i\n' 2>/dev/null || true; } | sort; }
findq() { find "$@" 2>/dev/null || true; }

# Arm 1: a directory merely named target, with no cargo marker, is never touched.
mkdir -p "$ROOT/decoy/target/precious"
printf '[package]\nname = "decoy"\n' > "$ROOT/decoy/Cargo.toml"
printf 'do not delete me\n' > "$ROOT/decoy/target/precious/data.txt"
backdate "$ROOT/decoy/target" 400

# Arm 2: a stale, unlocked, genuine target dir is removed.
STALE=$(mk_real stale); backdate "$STALE/target" 90

# Arm 3: an active target dir is pruned, not cleaned: artifacts older than the
# prune age go, recent ones stay.
ACTIVE=$(mk_real active)
printf 'stale artifact\n' > "$ACTIVE/target/debug/deps/libstaleart-0000000000000000.rlib"
touch -d "90 days ago" "$ACTIVE/target/debug/deps/libstaleart-0000000000000000.rlib"

# Arm 4: a stale target dir whose Cargo lock is held by an otherwise idle lane.
# The liveness scan excludes the lock fd, so this arm reaches the flock
# predicate instead of tripping LIVE.
LOCKED=$(mk_real locked); backdate "$LOCKED/target" 90
touch "$LOCKED/target/.klaffat-cargo.lock"
exec {held}>>"$LOCKED/target/.klaffat-cargo.lock"
flock -n "$held" || { echo "FATAL: could not take fixture lock"; exit 1; }

# Arm 5: a stale target dir with no manifest beside it is kept: the scoped tool
# has nothing to aim at.
mkdir -p "$ROOT/nomanifest/target"
printf '%s\n' "$CARGO_TAG" > "$ROOT/nomanifest/target/CACHEDIR.TAG"
backdate "$ROOT/nomanifest/target" 90

# Arm 6, deep mtime: `cargo check` writes into target/debug/deps/, bumping deps/
# but not debug/ or target/, so an age read from the depth-1 entries calls a
# tree built seconds ago 90 days old.
DEEP=$(mk_real deep); backdate "$DEEP/target" 90
printf 'pub fn f() -> u32 { 2 }\n' > "$DEEP/src/lib.rs"
( cd "$DEEP" && cargo check --offline ) > "$TMPDIR/build-deep-recheck.log" 2>&1 \
  || { echo "FATAL: cargo check failed for the deep fixture"; cat "$TMPDIR/build-deep-recheck.log"; exit 1; }
# Assert the trap shape before the sweep, since pruning bumps debug/'s mtime:
# depth-1 must read as ancient while the tree as a whole is seconds old. A
# uniformly backdated fixture would pass a script that has the bug.
deep_now=$(date +%s)
deep_d1=$(findq "$DEEP/target" -maxdepth 1 -mindepth 1 -printf '%T@\n' | sort -n | tail -1 | cut -d. -f1)
deep_all=$(findq "$DEEP/target" -mindepth 1 -printf '%T@\n' | sort -n | tail -1 | cut -d. -f1)
test -n "$deep_d1" && test -n "$deep_all" \
  || { echo "FAIL arm6 fixture: could not read the deep fixture's mtimes"; exit 1; }
test "$(((deep_now - deep_d1) / 86400))" -ge 14 \
  || { echo "FAIL arm6 fixture: depth-1 reads $(((deep_now - deep_d1) / 86400))d — this arm no longer reproduces the trap"; exit 1; }
test "$(((deep_now - deep_all) / 86400))" -eq 0 \
  || { echo "FAIL arm6 fixture: the tree is not actually fresh — nothing was written deep inside it"; exit 1; }
echo "arm6 fixture: depth-1 reads $(((deep_now - deep_d1) / 86400))d, deepest write $(((deep_now - deep_all) / 86400))d"

# Host /proc shape. On a real host most /proc/N/{cwd,fd,maps} belong to other
# users and are unreadable, so `find` and `gawk` exit non-zero even when they
# matched, and a liveness test that reads their exit status calls every live
# directory idle. The single-uid sandbox has no such entries; a non-dumpable
# process of this uid gets root-owned /proc entries, which is the host's shape.
python3 -c 'import ctypes, time; ctypes.CDLL(None).prctl(4, 0, 0, 0, 0); time.sleep(600)' &
ndpid=$!
sleep 1
# Open, don't `test -r`: maps is mode 0444 whatever the dumpable flag, and
# the ptrace access check that refuses it only happens at open().
! cat "/proc/$ndpid/maps" >/dev/null 2>&1 && ! readlink "/proc/$ndpid/cwd" >/dev/null 2>&1 \
  || { echo "FATAL host-shape: the non-dumpable neighbour's /proc entries are readable — arms 7-7e would not model the host"; exit 1; }

# Arm 7, live: a process holding an fd on a real artifact inside a stale target
# dir protects the whole directory.
LIVEWT=$(mk_real livefd); backdate "$LIVEWT/target" 90
exec {livefd}<"$LIVEWT/target/.rustc_info.json"

# Arm 7b, cwd: a shell sitting in the target dir holds no fd inside it, so only
# the cwd scan can see it.
CWDWT=$(mk_real livecwd); backdate "$CWDWT/target" 90
( cd "$CWDWT/target" && exec sleep 300 ) &
cwdpid=$!

# Arm 7c, mapped file: a running rustc, or a binary executing from the tree,
# maps files out of the target dir with no fd or cwd there, so only the maps
# scan sees it.
MAPWT=$(mk_real livemap)
# Keep the basename: nixpkgs' coreutils is a multi-call binary that
# dispatches on argv[0], so a copy named anything else exits immediately
# with "unknown program" and the fixture would silently test nothing.
cp "$(command -v sleep)" "$MAPWT/target/debug/sleep"
# Backdate after copying: the copy bumps debug/'s mtime, which would make the
# fixture merely active.
backdate "$MAPWT/target" 90
"$MAPWT/target/debug/sleep" 300 &
mappid=$!
sleep 1   # let it map itself in
grep -qF "$MAPWT/target/debug/sleep" "/proc/$mappid/maps" \
  || { echo "FATAL arm7c: fixture process is not mapped out of the target dir"; exit 1; }

# Arm 7d, pattern characters in the path: a match that treats the directory as
# a glob (`find -lname "$dir/*"`) never matches a worktree named with [ ] * ?.
GLOBWT=$(mk_real globcwd 'glob [1]'); backdate "$GLOBWT/target" 90
( cd "$GLOBWT/target" && exec sleep 300 ) &
globpid=$!

# Arm 7e, spaces in a mapped path: /proc/N/maps is whitespace-separated, so
# reading the path as field 6 truncates "map [1]/..." and never matches.
SPMAPWT=$(mk_real spacemap 'map [1]')
cp "$(command -v sleep)" "$SPMAPWT/target/debug/sleep"
backdate "$SPMAPWT/target" 90
"$SPMAPWT/target/debug/sleep" 300 &
spmappid=$!
sleep 1
grep -qF "$SPMAPWT/target/debug/sleep" "/proc/$spmappid/maps" \
  || { echo "FATAL arm7e: fixture process is not mapped out of the target dir"; exit 1; }

# Arm 8, errexit: writeShellApplication's preamble sets errexit, which the
# script's own `set -uo pipefail` does not clear, so one unreadable subdir could
# abort the whole sweep. The summary line is reached only if the loop completed.
UNREAD=$(mk_real unreadable)
mkdir -p "$UNREAD/target/debug/locked-away"
printf 'x\n' > "$UNREAD/target/debug/locked-away/thing"
# Backdate BEFORE chmod; chmod changes ctime, not mtime.
backdate "$UNREAD/target" 90
# ...then write something fresh inside and make the directory unwalkable: an
# incomplete walk sees nothing recent and would call the tree stale. Staleness
# that could not be established must not be assumed.
printf 'built just now\n' > "$UNREAD/target/debug/locked-away/fresh"
# The directory's own mtime must read old, or find sees a recent hit and never
# tries to descend.
touch -d "90 days ago" "$UNREAD/target/debug/locked-away"
chmod 000 "$UNREAD/target/debug/locked-away"

# Arm 9, adopt: a detached dir left by a sweep killed mid-clean is adopted on
# the next run, but only when the pid that detached it is gone.
DEADPID=4194300
test ! -d "/proc/$DEADPID" || { echo "FATAL: fixture pid $DEADPID exists"; exit 1; }
ORPHAN=$(mk_real orphan)
mv "$ORPHAN/target" "$ORPHAN/target.sweeping.$DEADPID"
# A running sweep's detached dir. The pid must look like a sweep, since a live
# pid alone is not proof (9b). Not `exec -a … sleep`: coreutils' sleep
# dispatches on argv[0] (7c).
python3 -c 'import time; time.sleep(300)' cargo-target-sweep &
sweeppid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  grep -qa cargo-target-sweep "/proc/$sweeppid/cmdline" 2>/dev/null && break; sleep 0.1
done
grep -qa cargo-target-sweep "/proc/$sweeppid/cmdline" \
  || { echo "FATAL arm9: the stand-in sweep process does not carry the sweep's name"; exit 1; }
INUSE=$(mk_real inuse)
mv "$INUSE/target" "$INUSE/target.sweeping.$sweeppid"

# 9b pid reuse: the dead sweep's pid now belongs to an unrelated live process.
# Gating on /proc/<pid> alone would keep the dir forever.
REUSED=$(mk_real reused)
mv "$REUSED/target" "$REUSED/target.sweeping.$cwdpid"

# 9c an unrecognised suffix is kept, and says so
NONNUM=$(mk_real nonnum)
mv "$NONNUM/target" "$NONNUM/target.sweeping.abc"

# 9d a dead sweep's detached dir that a process is nonetheless inside
ORPHLIVE=$(mk_real orphlive)
mv "$ORPHLIVE/target" "$ORPHLIVE/target.sweeping.$DEADPID"
( cd "$ORPHLIVE/target.sweeping.$DEADPID" && exec sleep 300 ) &
orphlivepid=$!

# 9e a dead sweep's detached dir with no manifest to clean it through
mkdir -p "$ROOT/orphnoman/target.sweeping.$DEADPID"
printf 'x\n' > "$ROOT/orphnoman/target.sweeping.$DEADPID/junk"

# 9f a dead sweep's detached dir whose lock file a lane holds open — the
# lane that opened it in the detach window and is blocked in flock(). It
# holds no other fd, no cwd and no mapping, so only the waiter check sees it.
ORPHWAIT=$(mk_real orphwait)
: > "$ORPHWAIT/target/.klaffat-cargo.lock"
mv "$ORPHWAIT/target" "$ORPHWAIT/target.sweeping.$DEADPID"
sleep 300 3>>"$ORPHWAIT/target.sweeping.$DEADPID/.klaffat-cargo.lock" &
orphwaitpid=$!

# Arm 14, a lane waiting on the lock: with-cargo-lock opens .klaffat-cargo.lock,
# then blocks in flock(LOCK_EX), holding nothing but that fd, which the liveness
# scan excludes. Detaching would hand it the flock on the detached inode while
# a second lane locks the new target/.
WAITWT=$(mk_real waiter)
: > "$WAITWT/target/.klaffat-cargo.lock"
backdate "$WAITWT/target" 90
sleep 300 3>>"$WAITWT/target/.klaffat-cargo.lock" &
waitpid=$!

# Arm 16: a worktree that is a symlink to a tree outside the root must never be
# detached, cleaned or pruned.
LINKSRC=$(mk_real linksrc)
mkdir -p "$TMPDIR/outside-root"
mv "$LINKSRC" "$TMPDIR/outside-root/linksrc"
ln -s "$TMPDIR/outside-root/linksrc" "$ROOT/linked"
backdate "$TMPDIR/outside-root/linksrc/target" 90

# Arm 17, recheck downgrade: staleness is decided before the lock and asked
# again under it, so a tree written to in between must be pruned, never
# cleaned. The writer fires on the sweep's creation of the lock file; the
# recheck sits behind `cargo metadata` and `du`, so the write lands first.
RECHK=$(mk_real recheck); backdate "$RECHK/target" 90
( inotifywait -qq -e create "$RECHK/target" \
    && printf 'fresh\n' > "$RECHK/target/debug/written-mid-sweep" ) &
rechkpid=$!

# Dry run: the same verdicts, and a byte-identical filesystem.
snapshot > before.txt
CARGO_TARGET_SWEEP_DRY_RUN=1 cargo-target-sweep > dry.log 2>&1 || true
snapshot > after.txt
echo "--- dry run ---"; cat dry.log

if ! diff -u before.txt after.txt > dryrun.diff; then
  echo "FAIL dry-run: the dry run modified the filesystem:"; cat dryrun.diff; exit 1
fi
test -z "$(findq "$ROOT" -name .klaffat-cargo.lock -newer before.txt)" \
  || { echo "FAIL dry-run: created a cargo lock file"; exit 1; }
grep -q 'WOULD-CLEAN.*stale' dry.log \
  || { echo "FAIL dry-run: did not plan to clean the stale target"; exit 1; }
grep -q 'WOULD-ADOPT.*orphan' dry.log \
  || { echo "FAIL dry-run: did not plan to adopt the detached dir"; exit 1; }
# ...and the KEEP verdicts: a dry run that plans to clean a locked or live
# directory misreports the real run.
for d in "$LOCKED" "$LIVEWT" "$CWDWT" "$MAPWT" "$GLOBWT" "$SPMAPWT" "$WAITWT" "$UNREAD"; do
  grep -qF "KEEP   $d/target — " dry.log \
    || { echo "FAIL dry-run: did not keep $d/target"; exit 1; }
  if grep -E '^WOULD-CLEAN' dry.log | grep -qF " $d/target"; then
    echo "FAIL dry-run: planned to clean $d/target"; exit 1
  fi
done

cargo-target-sweep > run.log 2>&1 || true
echo "--- real run ---"; cat run.log

exec {held}>&-
exec {livefd}>&-
livepids="$cwdpid $mappid $globpid $spmappid $ndpid $sweeppid $orphlivepid $orphwaitpid $waitpid $rechkpid"
# shellcheck disable=SC2086
kill $livepids 2>/dev/null || true
for p in $livepids; do wait "$p" 2>/dev/null || true; done

test -f "$ROOT/decoy/target/precious/data.txt" \
  || { echo "FAIL arm1: deleted a directory that only happened to be named target"; exit 1; }
grep -q 'KEEP.*decoy.*no cargo marker' run.log \
  || { echo "FAIL arm1: decoy was not kept for the documented reason"; exit 1; }

# arm 2: detached before being cleaned (arm 11 shows why).
test ! -e "$STALE/target" \
  || { echo "FAIL arm2: stale target dir survived"; exit 1; }
test -f "$STALE/Cargo.toml" && test -f "$STALE/src/lib.rs" \
  || { echo "FAIL arm2: sweep destroyed source next to the target dir"; exit 1; }
test -z "$(findq "$STALE" -maxdepth 1 -name 'target.sweeping.*')" \
  || { echo "FAIL arm2: detached dir was left behind"; exit 1; }
d_line=$(grep -n "DETACH $STALE/target" run.log | head -1 | cut -d: -f1)
c_line=$(grep -n "CLEAN .*$STALE/target\$" run.log | head -1 | cut -d: -f1)
test -n "$d_line" && test -n "$c_line" && [ "$d_line" -lt "$c_line" ] \
  || { echo "FAIL arm2: clean was not preceded by a detach (detach=$d_line clean=$c_line)"; exit 1; }

grep -q "PRUNE .*$ACTIVE/target" run.log \
  || { echo "FAIL arm3: an active target dir was not pruned"; cat run.log; exit 1; }
grep -q "CLEAN .*$ACTIVE/target" run.log \
  && { echo "FAIL arm3: an active target dir was cleaned wholesale"; exit 1; }
test ! -e "$ACTIVE/target/debug/deps/libstaleart-0000000000000000.rlib" \
  || { echo "FAIL arm3: prune left the stale artifact behind — pass B does nothing"; exit 1; }
test -n "$(findq "$ACTIVE/target" -name 'libactive*')" \
  || { echo "FAIL arm3: prune removed the current build artifacts"; exit 1; }

test -d "$LOCKED/target" \
  || { echo "FAIL arm4: deleted a target dir an in-flight lane was holding"; exit 1; }
grep -q "KEEP   $LOCKED/target — cargo lock held by a running lane" run.log \
  || { echo "FAIL arm4: locked dir not kept by the flock predicate"; cat run.log; exit 1; }

test -d "$ROOT/nomanifest/target" \
  || { echo "FAIL arm5: swept a target dir with no manifest"; exit 1; }
grep -q 'KEEP.*nomanifest.*no Cargo\.toml' run.log \
  || { echo "FAIL arm5: nomanifest not kept for the documented reason"; exit 1; }

# arm 6: its trap-shape guard runs at fixture creation.
grep -q "CLEAN .*$DEEP/target" run.log \
  && { echo "FAIL arm6: a tree written to seconds ago was judged stale from depth-1 mtimes"; exit 1; }
test -d "$DEEP/target" \
  || { echo "FAIL arm6: deleted a target dir that was written to seconds ago"; exit 1; }

test -d "$LIVEWT/target" \
  || { echo "FAIL arm7: deleted a target dir with a live fd inside it"; exit 1; }
grep -q "KEEP   $LIVEWT/target — LIVE" run.log \
  || { echo "FAIL arm7: live dir not kept for the documented reason"; cat run.log; exit 1; }

test -d "$CWDWT/target" \
  || { echo "FAIL arm7b: deleted a target dir a process was sitting in"; exit 1; }
grep -q "KEEP   $CWDWT/target — LIVE" run.log \
  || { echo "FAIL arm7b: the cwd branch of the liveness scan did not fire"; cat run.log; exit 1; }

test -d "$MAPWT/target" \
  || { echo "FAIL arm7c: deleted a target dir a running process was mapped out of"; exit 1; }
grep -q "KEEP   $MAPWT/target — LIVE" run.log \
  || { echo "FAIL arm7c: the mapped-file branch of the liveness scan did not fire"; cat run.log; exit 1; }

test -d "$GLOBWT/target" \
  || { echo "FAIL arm7d: deleted a target dir a process was sitting in (glob chars in path)"; exit 1; }
grep -qF "KEEP   $GLOBWT/target — LIVE" run.log \
  || { echo "FAIL arm7d: liveness treated the path as a pattern"; cat run.log; exit 1; }

test -d "$SPMAPWT/target" \
  || { echo "FAIL arm7e: deleted a target dir a process was mapped out of (space in path)"; exit 1; }
grep -qF "KEEP   $SPMAPWT/target — LIVE" run.log \
  || { echo "FAIL arm7e: the maps scan truncated a path at a space"; cat run.log; exit 1; }

test -d "$UNREAD/target" \
  || { echo "FAIL arm8: detached a tree whose staleness could not be established"; exit 1; }
test -f "$UNREAD/target/debug/locked-away/fresh" 2>/dev/null \
  || chmod 755 "$UNREAD/target/debug/locked-away" 2>/dev/null || true
grep -q "KEEP   $UNREAD/target — could not walk the whole tree" run.log \
  || { echo "FAIL arm8: the incomplete walk was not reported as unprovable"; cat run.log; exit 1; }
grep -q '^cargo-target-sweep: cleaned=' run.log \
  || { echo "FAIL arm8: the sweep aborted before its summary — errexit killed the loop"; exit 1; }

test ! -e "$ORPHAN/target.sweeping.$DEADPID" \
  || { echo "FAIL arm9: a detached dir from a dead sweep was not adopted"; exit 1; }
grep -q "ADOPT .*$ORPHAN/target.sweeping.$DEADPID" run.log \
  || { echo "FAIL arm9: adoption not logged"; exit 1; }
test -d "$INUSE/target.sweeping.$sweeppid" \
  || { echo "FAIL arm9: stole a detached dir belonging to a LIVE sweep"; exit 1; }
grep -qF "KEEP   $INUSE/target.sweeping.$sweeppid — detached by a sweep that is still running" run.log \
  || { echo "FAIL arm9: keeping a running sweep's detached dir was not logged"; exit 1; }

test ! -e "$REUSED/target.sweeping.$cwdpid" \
  || { echo "FAIL arm9b: a dead sweep's detached dir was kept because its pid was reused"; cat run.log; exit 1; }
grep -qF "ADOPT  $REUSED/target.sweeping.$cwdpid" run.log \
  || { echo "FAIL arm9b: adoption past a reused pid was not logged"; exit 1; }

test -d "$NONNUM/target.sweeping.abc" \
  || { echo "FAIL arm9c: removed a detached dir whose suffix is not a pid"; exit 1; }
grep -qF "KEEP   $NONNUM/target.sweeping.abc — unrecognised detached-dir suffix" run.log \
  || { echo "FAIL arm9c: an unrecognised detached dir was skipped silently"; cat run.log; exit 1; }
test -d "$ROOT/orphnoman/target.sweeping.$DEADPID" \
  || { echo "FAIL arm9e: removed a detached dir with no manifest"; exit 1; }
grep -qF "KEEP   $ROOT/orphnoman/target.sweeping.$DEADPID — no Cargo.toml beside it" run.log \
  || { echo "FAIL arm9e: a manifest-less detached dir was skipped silently"; cat run.log; exit 1; }

test -d "$ORPHLIVE/target.sweeping.$DEADPID" \
  || { echo "FAIL arm9d: adopted a detached dir a process was sitting in"; exit 1; }
grep -qF "KEEP   $ORPHLIVE/target.sweeping.$DEADPID — LIVE" run.log \
  || { echo "FAIL arm9d: live detached dir not kept for the documented reason"; cat run.log; exit 1; }

test -d "$ORPHWAIT/target.sweeping.$DEADPID" \
  || { echo "FAIL arm9f: adopted a detached dir whose lock a lane was waiting on"; exit 1; }
grep -qF "KEEP   $ORPHWAIT/target.sweeping.$DEADPID — LIVE" run.log \
  || { echo "FAIL arm9f: waiting lane on a detached dir not detected"; cat run.log; exit 1; }

test -d "$WAITWT/target" \
  || { echo "FAIL arm14: detached a target dir a lane was waiting to build in"; exit 1; }
grep -qF "KEEP   $WAITWT/target — a lane is waiting on its cargo lock" run.log \
  || { echo "FAIL arm14: a waiting lane was not detected"; cat run.log; exit 1; }

test -f "$TMPDIR/outside-root/linksrc/target/.rustc_info.json" \
  || { echo "FAIL arm16: swept a target dir outside the root through a symlinked worktree"; exit 1; }
if grep -E '^(DETACH|CLEAN|PRUNE)' run.log | grep -qF "$ROOT/linked/"; then
  echo "FAIL arm16: acted on a symlinked worktree"; exit 1
fi

test -f "$RECHK/target/debug/written-mid-sweep" \
  || { echo "FAIL arm17: the mid-sweep write never happened, or was swept — this arm proves nothing"; cat run.log; exit 1; }
grep -qF "RECHECK $RECHK/target became active while it was being measured" run.log \
  || { echo "FAIL arm17: the recheck did not downgrade a tree written to mid-sweep"; cat run.log; exit 1; }
grep -qE "^(DETACH|CLEAN) .*$RECHK/target" run.log \
  && { echo "FAIL arm17: cleaned a tree written to mid-sweep"; exit 1; }

# Arm 10, age regression: taking the Cargo lock creates .klaffat-cargo.lock in
# the target dir and bumps the dir's mtime. Were age read from the directory
# itself, each sweep would reset the age of everything it inspected and nothing
# would ever be cleaned. A dry run writes nothing, so this uses the real run
# above, which took the lock on livefd's target and kept it for the live fd.
test -f "$LIVEWT/target/.klaffat-cargo.lock" \
  || { echo "FAIL arm10: the real run never created a lock file — this arm would prove nothing"; exit 1; }
lockmt=$(stat -c %Y "$LIVEWT/target")
nowmt=$(date +%s)
test "$((nowmt - lockmt))" -lt 86400 \
  || { echo "FAIL arm10: taking the lock did not bump the directory mtime — the hazard is not present"; exit 1; }
CARGO_TARGET_SWEEP_DRY_RUN=1 cargo-target-sweep > age2.log 2>&1 || true
grep -q "WOULD-CLEAN.*$LIVEWT/target" age2.log \
  || { echo "FAIL arm10: a prior sweep reset the directory's age — the job would never clean anything again"; cat age2.log; exit 1; }

# Arm 11, the detach primitive, replayed with mv + cargo clean (arm 2 asserts
# the script uses it). `cargo clean` unlinks the lock file the sweep holds, so
# a competing lane would recreate it, take the flock and build into a directory
# whose files are disappearing.
PROP=$(mk_real property)
: > "$PROP/target/.klaffat-cargo.lock"
exec {sweepfd}>>"$PROP/target/.klaffat-cargo.lock"
flock -n "$sweepfd" || { echo "FATAL: could not take property-arm lock"; exit 1; }
ino_held=$(stat -c %i "$PROP/target/.klaffat-cargo.lock")
mv "$PROP/target" "$PROP/target.sweeping.probe"
# A lane arriving now makes its own target dir and its own lock.
mkdir -p "$PROP/target"
: > "$PROP/target/.klaffat-cargo.lock"
ino_lane=$(stat -c %i "$PROP/target/.klaffat-cargo.lock")
printf 'lane artifact\n' > "$PROP/target/lane-is-building"
test "$ino_held" != "$ino_lane" \
  || { echo "FAIL arm11: detach did not separate the inodes"; exit 1; }
CARGO_TARGET_DIR="$PROP/target.sweeping.probe" cargo clean --manifest-path "$PROP/Cargo.toml" >/dev/null 2>&1
exec {sweepfd}>&-
test ! -e "$PROP/target.sweeping.probe" \
  || { echo "FAIL arm11: the detached dir was not cleaned"; exit 1; }
test -f "$PROP/target/lane-is-building" \
  || { echo "FAIL arm11: cleaning the detached dir destroyed the lane's fresh target dir"; exit 1; }

# Arm 12, redirected target dir: besides CARGO_TARGET_DIR, CARGO_BUILD_TARGET_DIR
# and `build.target-dir` in $CARGO_HOME/config.toml move it, and the latter is
# read in production (a user unit with CARGO_HOME=~/.cargo). The sweep must
# refuse rather than aim a clean at a path it never inspected.
REDIR=$(mk_real redirected); backdate "$REDIR/target" 90
mkdir -p "$TMPDIR/elsewhere"
printf 'precious\n' > "$TMPDIR/elsewhere/do-not-delete"
printf '[build]\ntarget-dir = "%s"\n' "$TMPDIR/elsewhere" > "$CARGO_HOME/config.toml"
cargo-target-sweep > redir.log 2>&1 || true
rm -f "$CARGO_HOME/config.toml"
echo "--- redirect run ---"; cat redir.log
test -d "$REDIR/target" \
  || { echo "FAIL arm12: swept a target dir cargo resolves somewhere else"; exit 1; }
test -f "$TMPDIR/elsewhere/do-not-delete" \
  || { echo "FAIL arm12: the clean was aimed at the redirected directory"; exit 1; }
grep -q "KEEP   $REDIR/target — cargo resolves this manifest's target dir to '$TMPDIR/elsewhere' — refusing to aim a clean elsewhere" redir.log \
  || { echo "FAIL arm12: redirection was not detected"; cat redir.log; exit 1; }

# The same hazard via the environment.
REDIR2=$(mk_real redirected-env); backdate "$REDIR2/target" 90
CARGO_BUILD_TARGET_DIR="$TMPDIR/elsewhere" cargo-target-sweep > redir2.log 2>&1 || true
test -f "$TMPDIR/elsewhere/do-not-delete" \
  || { echo "FAIL arm12b: CARGO_BUILD_TARGET_DIR from the environment redirected the clean"; exit 1; }
test ! -e "$REDIR2/target" \
  || { echo "FAIL arm12b: unsetting CARGO_BUILD_TARGET_DIR did not restore normal operation"; cat redir2.log; exit 1; }

# Arm 13, the unit must be able to fail: systemd takes the last command's status
# as the result and the script ends with a log line, so a failed detach or
# clean must still exit non-zero.
UNDET=$(mk_real undetachable); backdate "$UNDET/target" 90
chmod 555 "$UNDET"          # parent unwritable => the rename must fail
set +e
cargo-target-sweep > failrun.log 2>&1
failrc=$?
set -e
chmod 755 "$UNDET"
echo "--- failing run (rc=$failrc) ---"; cat failrun.log
grep -q "FAIL   could not detach $UNDET/target" failrun.log \
  || { echo "FAIL arm13: the fixture did not actually fail to detach — the arm proves nothing"; exit 1; }
test "$failrc" -ne 0 \
  || { echo "FAIL arm13: a run with a failed detach still exited 0 — systemd would call this a success"; exit 1; }
grep -qE '^cargo-target-sweep: .*failed=[1-9]' failrun.log \
  || { echo "FAIL arm13: the summary did not count the failure"; exit 1; }
test -d "$UNDET/target" \
  || { echo "FAIL arm13: the undetachable target dir went away anyway"; exit 1; }

# Also pin the other half: a clean run must exit 0, or the unit would be
# reported as failed every single day.
set +e
CARGO_TARGET_SWEEP_DRY_RUN=1 cargo-target-sweep > okrun.log 2>&1
okrc=$?
set -e
test "$okrc" -eq 0 \
  || { echo "FAIL arm13: a run with no failures exited $okrc"; cat okrun.log; exit 1; }

# Arm 15, a failed prune is a failure: cargo-sweep exits 0 when it cannot remove
# files, printing only "[WARN] Failed to remove".
PFAIL=$(mk_real prunefail)
printf 'stale artifact\n' > "$PFAIL/target/debug/deps/libstaleart-0000000000000000.rlib"
touch -d "90 days ago" "$PFAIL/target/debug/deps/libstaleart-0000000000000000.rlib"
chmod 555 "$PFAIL/target/debug/deps"
set +e
cargo-target-sweep > prunefail.log 2>&1
pfrc=$?
set -e
chmod 755 "$PFAIL/target/debug/deps"
echo "--- prune-failure run (rc=$pfrc) ---"; cat prunefail.log
test -f "$PFAIL/target/debug/deps/libstaleart-0000000000000000.rlib" \
  || { echo "FAIL arm15: the fixture's artifact was removed — the arm proves nothing"; exit 1; }
grep -qF "PRUNE  $PFAIL/target" prunefail.log \
  && { echo "FAIL arm15: logged PRUNE although cargo sweep could not remove anything"; exit 1; }
grep -qF "FAIL   cargo sweep could not remove artifacts in $PFAIL/target" prunefail.log \
  || { echo "FAIL arm15: a failed prune was not reported as a failure"; exit 1; }
test "$pfrc" -ne 0 \
  || { echo "FAIL arm15: a run whose prune failed still exited 0"; exit 1; }

# Drift gate: the deployed user unit must exec exactly the derivation tested here.
expected="@sweepScript@/bin/cargo-target-sweep"
if [ "$deployedExecStart" != "$expected" ]; then
  echo "FAIL drift: unit execs '$deployedExecStart' but the tested derivation is '$expected'"
  exit 1
fi

# Schedule gate: the two sweeps walk the same trees, so their windows (first
# elapse plus randomized delay, as systemd computes them) must not overlap.
# String inequality is not enough: 'daily' and '*-*-* 00:00:00' are the same.
tod() { # OnCalendar -> seconds after midnight of its next elapse
  systemd-analyze calendar --iterations=1 "$1" \
    | awk '/Next elapse:/ { split($5, t, ":"); print t[1] * 3600 + t[2] * 60 + t[3]; exit }'
}
span() { # timespan -> whole seconds
  systemd-analyze timespan "$1" | awk 'NF == 2 && $2 ~ /^[0-9]+$/ { print int($2 / 1000000); exit }'
}
a=$(tod "$OnCalendar"); da=$(span "$RandomizedDelaySec")
b=$(tod "$wtOnCalendar"); db=$(span "$wtRandomizedDelaySec")
test -n "$a" && test -n "$da" && test -n "$b" && test -n "$db" \
  || { echo "FAIL schedule: could not compute the timer windows (a=$a da=$da b=$b db=$db)"; exit 1; }
for shift in -86400 0 86400; do
  if [ "$a" -le $((b + shift + db)) ] && [ $((b + shift)) -le $((a + da)) ]; then
    echo "FAIL schedule: cargo-target-sweep [$a, +$da s] overlaps worktree-sweep [$b, +$db s]"
    exit 1
  fi
done
echo "schedule: cargo-target-sweep '$OnCalendar' +$RandomizedDelaySec; worktree-sweep '$wtOnCalendar' +$wtRandomizedDelaySec"

echo "all cargo-target-sweep contract arms passed"
touch $out
