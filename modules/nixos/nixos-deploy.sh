set -euo pipefail
STATE=/var/lib/nixos-deploy
mkdir -p "$STATE"
touch "$STATE/poison-latch"

exec {lock_fd}>"$STATE/lock"
flock -n "$lock_fd" || { echo "another run in progress; exiting"; exit 0; }

# Older deploys recorded the SHA in last-deployed-sha; carry it forward to
# last-good so the first tick stays a no-op.
if [ -e "$STATE/last-deployed-sha" ]; then
  mv "$STATE/last-deployed-sha" "$STATE/last-good"
fi

if [ -e "$STATE/manual-hold" ]; then
  echo "manual-hold present; halting"
  echo "  to clear: sudo rm $STATE/manual-hold"
  exit 1
fi

# Rollback guard: after `nixos-rebuild switch --rollback` or
# `nix-env --switch-generation`, the active generation is older than the newest.
# Respect that instead of re-applying origin/main; a forward
# `sudo nixos-rebuild switch` resumes. Generations, not toplevel hashes: any
# local rebuild can change the hash.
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

# Root reads the branch's SHA from the remote itself: one ref, no objects, the
# only network input root acts on. Bounded like the fetch stage; a failure is
# a retry next tick, not a poisoned commit.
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

# Exact poison match needs no objects; skip before fetching.
if grep -qFx "$target_sha" "$STATE/poison-latch"; then
  echo "$target_sha is poisoned; skipping"
  exit 0
fi

if ! @package@/bin/systemctl start nixos-deploy-fetch.service; then
  echo "fetch stage failed (nixos-deploy-fetch.service); releasing lock, will retry next tick"
  exit 1
fi

# Import exactly target_sha from the fetch stage. The upload-pack end runs as
# @fetchUser@, with the lock fd closed so it cannot hold the lock. fsckObjects
# rejects malformed objects (e.g. `.git` tree entries). A missing object is a
# retry, not a poisoned SHA.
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

# Poison-latch auto-clear, which needs the imported history.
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

if [ -n "$recorded_sha" ] && [ "$target_sha" = "$recorded_sha" ]; then
  echo "already at $target_sha; no-op"
  exit 0
fi

# Deploy only from a tree no other uid can modify: a non-root owner or a group-
# or world-writable entry, here or in a parent, could change what root
# evaluates. Not the commit's fault, so no poison.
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
  # last-good is the next tick's idempotency input and the operator-facing record
  # of what is deployed (CLAUDE.md, Deploy workflow).
  printf '%s\n' "$target_sha" > "$STATE/last-good"
  touch "$STATE/has-deployed"
  # A user path unit watches this and runs notify-send.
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
