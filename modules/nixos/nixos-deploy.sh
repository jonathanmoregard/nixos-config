set -euo pipefail
STATE=/var/lib/nixos-deploy
mkdir -p "$STATE"
touch "$STATE/poison-latch"

exec {lock_fd}>"$STATE/lock"
flock -n "$lock_fd" || { echo "another run in progress; exiting"; exit 0; }

# One-shot migration: the pull-based rewrite (4ad9306, 2026-05-06)
# renamed the previous module's `last-good` state file to
# `last-deployed-sha`, orphaning the on-disk `last-good` the docs
# advertise — it froze at the old module's final deploy while
# deploys kept succeeding. The record lives at `last-good` again;
# carry a pre-rename value forward (clobbering the frozen copy)
# so the first post-fix tick stays a no-op, and remove the old
# name so no second stale file is left behind.
if [ -e "$STATE/last-deployed-sha" ]; then
  mv "$STATE/last-deployed-sha" "$STATE/last-good"
fi

if [ -e "$STATE/manual-hold" ]; then
  echo "manual-hold present; halting"
  echo "  to clear: sudo rm $STATE/manual-hold"
  exit 1
fi

# Rollback guard: respect explicit user rollbacks.
#
# When the user runs `nixos-rebuild switch --rollback` (or
# `nix-env --switch-generation N`), the system profile symlink
# points at gen N-1 even though gen N still exists. That's the
# canonical "I want to stay on this older generation" signal.
# Auto-deploy must not clobber it by re-applying origin/main.
#
# nix-env --list-generations marks the active generation with
# "(current)"; the highest-numbered line is the newest. If active
# < latest, the user pinned an older gen — halt.
#
# The previous design compared /run/current-system store-hash to
# a recorded toplevel path; that fired on any local rebuild,
# including identical-source rebuilds that just happened to
# produce a different drv hash, and required manual state-file
# deletion to recover. Generation comparison is what Nix already
# uses to model rollback, so the check costs nothing extra.
#
# Resume path: `sudo nixos-rebuild switch` forward — that
# advances the profile to a new latest, active==latest again,
# auto-deploy proceeds on the next tick.
gens=$(nix-env --list-generations -p /nix/var/nix/profiles/system)
active_gen=$(echo "$gens" | awk '/\(current\)/ {print $1}')
latest_gen=$(echo "$gens" | awk 'END {print $1}')
if [ -n "$active_gen" ] && [ -n "$latest_gen" ] && [ "$active_gen" -lt "$latest_gen" ]; then
  echo "active system generation $active_gen < latest $latest_gen; halting"
  echo "  (rollback in effect; refusing to clobber)"
  echo "  to resume: sudo nixos-rebuild switch"
  exit 0
fi

# Idempotency input: SHA of the last successfully-deployed commit.
recorded_sha=""
{ IFS= read -r recorded_sha || true; } < "$STATE/last-good" 2>/dev/null || true

cd "@workingDir@"

# Step 4: decide WHAT to deploy. Root reads the branch's SHA from
# the remote itself: one ref, no objects, and the only network
# input root acts on. Everything bulk comes from the fetch stage,
# which cannot change what this SHA names (see the header).
# Same bounds as the fetch stage (incident 2026-06-14: an unbounded
# network op wedged this unit for 17h holding the flock). On
# failure: release the flock (exit) and let the next tick retry —
# a transient network blip is NOT a poisoned commit.
export GIT_SSH_COMMAND=@gitSshCommand@
export GIT_TERMINAL_PROMPT=0
if ! ls_remote=$(timeout 60 git ls-remote --exit-code \
    @remote@ @heads_branch@); then
  echo "git ls-remote failed or timed out (60s); releasing lock, will retry next tick"
  exit 1
fi
target_sha=$(printf '%s\n' "$ls_remote" | awk -v ref=@heads_branch@ '$2 == ref {print $1}')
if ! printf '%s' "$target_sha" | grep -qxE '[0-9a-f]{40}'; then
  echo "git ls-remote returned no usable SHA for @branch@: ${ls_remote@Q}; will retry next tick"
  exit 1
fi

# Step 5a: exact poison match needs no objects; skip before fetching.
if grep -qFx "$target_sha" "$STATE/poison-latch"; then
  echo "$target_sha is poisoned; skipping"
  exit 0
fi

# Step 5b: the unprivileged fetch stage downloads the objects.
if ! @package@/bin/systemctl start nixos-deploy-fetch.service; then
  echo "fetch stage failed (nixos-deploy-fetch.service); releasing lock, will retry next tick"
  exit 1
fi

# Step 5c: import exactly target_sha from the fetch stage into this
# root-owned repo. The upload-pack end runs as @fetchUser@; the lock
# fd is closed for it so it cannot hold or grow the lock file.
# fsckObjects rejects malformed objects (e.g. `.git` tree entries)
# before they land. A missing object is a retry, not a poisoned SHA.
if ! git -c fetch.fsckObjects=true -c protocol.version=2 \
    fetch --quiet --no-tags --no-write-fetch-head \
    --upload-pack=@uploadPackAsFetchUser@ \
    "file://@stagingRepo@" "+$target_sha:refs/nixos-deploy/incoming" \
    {lock_fd}>&-; then
  echo "import of $target_sha from the fetch stage failed; releasing lock, will retry next tick"
  exit 1
fi
if [ "$(git rev-parse --verify --quiet 'refs/nixos-deploy/incoming^{commit}')" != "$target_sha" ]; then
  echo "imported ref does not name $target_sha; refusing, will retry next tick"
  exit 1
fi
# Keep `git log origin/@branch@` in this tree truthful for humans.
git update-ref "refs/remotes/origin/@branch@" "$target_sha"

# Step 5d: poison-latch auto-clear (needs the imported history).
if [ -s "$STATE/poison-latch" ]; then
  all_ancestors=true
  while read -r poisoned; do
    [ -z "$poisoned" ] && continue
    if ! git merge-base --is-ancestor "$poisoned" "$target_sha" 2>/dev/null; then
      all_ancestors=false
      break
    fi
  done < "$STATE/poison-latch"
  if $all_ancestors; then
    echo "all latched SHAs are ancestors of $target_sha; clearing poison-latch"
    : > "$STATE/poison-latch"
  fi
fi

# Step 6: idempotency. recorded_sha was read at the top of the script.
if [ -n "$recorded_sha" ] && [ "$target_sha" = "$recorded_sha" ]; then
  echo "already at $target_sha; no-op"
  exit 0
fi

# Step 7: deploy — but only from a tree no other uid can modify.
# Checked, not assumed: if anything in the working tree (or a
# directory above it) is owned by a non-root uid or is group/world
# writable, that uid could change what root evaluates between this
# reset and the build. Not the commit's fault, so no poison.
foreign=$(find "$PWD" -xdev \( ! -uid 0 -o \( ! -type l -perm /022 \) \) -print -quit)
dir=$PWD
while [ -z "$foreign" ] && [ "$dir" != / ]; do
  dir=$(dirname "$dir")
  if [ "$(stat -c %u "$dir")" != 0 ] || [ $((8#$(stat -c %a "$dir") & 8#022)) -ne 0 ]; then
    foreign=$dir
  fi
done
if [ -n "$foreign" ]; then
  echo "refusing to build $target_sha: $foreign is owned by a non-root uid or group/world-writable"
  echo "  fix ownership/modes under $PWD (expected root-owned, no g/o write); next tick retries"
  exit 1
fi
echo "deploying $target_sha"
git reset --hard "$target_sha"
rebuild_marker=$(mktemp "$STATE/rebuild-started.XXXXXX")
trap 'rm -f "$rebuild_marker"' EXIT
set +e
@memoryRunner@/bin/nix-memory-run --nonblock -- \
  @rebuildStarter@/bin/nixos-deploy-rebuild-starter "$rebuild_marker" \
  nixos-rebuild switch --flake ".#@flakeAttr@"
deploy_rc=$?
set -e
rebuild_started=0
if [ -s "$rebuild_marker" ]; then
  rebuild_started=1
fi
if [ "$deploy_rc" -eq 0 ]; then
  # Record the deployed SHA in `last-good` — both the idempotency
  # input for the next tick AND the operator-facing "what's on the
  # box" record documented in CLAUDE.md's Deploy workflow. The
  # generation comparison above is what catches a human-driven
  # rollback — toplevel-hash tracking is no longer needed.
  printf '%s\n' "$target_sha" > "$STATE/last-good"
  touch "$STATE/has-deployed"
  # Trigger desktop notification (path-watcher in user systemd
  # picks this up; notify-send in the user service).
  touch "$STATE/notify-success"
  echo "deploy success: $target_sha"
  exit 0
elif [ "$deploy_rc" -eq 75 ] && [ "$rebuild_started" -eq 0 ]; then
  echo "deploy deferred: another memory-heavy job is active"
  exit 0
else
  echo "$target_sha" >> "$STATE/poison-latch"
  touch "$STATE/notify-failure"
  echo "deploy FAILED: $target_sha latched as poisoned"
  exit 1
fi
