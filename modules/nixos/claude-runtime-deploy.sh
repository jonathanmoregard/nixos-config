# 0755/0644 on everything written here, and that is load-bearing rather
# than tidy: claude-runtime-links.service runs as @consumer@ and its
# `-e` tests traverse THIS path, so a 0750 directory anywhere under
# @runtimeRoot@ makes the projection look half-built and the links unit
# refuse with exit 75.
umask 022

# No global git config, no credential prompts, no reading jonathan's
# ~/.gitconfig through some inherited HOME. The puller is generic over
# its target; everything it needs is passed explicitly below.
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_TERMINAL_PROMPT=0
export HOME=@runtimeRoot@

# NixOS puts no CA bundle in a service's environment, and git over HTTPS
# needs one. Naming it explicitly is cheaper than the class of failure
# where a fetch works interactively and fails under systemd — the shape
# that broke every injection-scanner call site when stdlib urllib needed
# SSL_CERT_FILE.
export GIT_SSL_CAINFO=/etc/ssl/certs/ca-bundle.crt

# Overridable so the vm-base lane can drive this script FOR REAL against
# a local bare repository over file://, offline, instead of asserting on
# its text. Same seam the links script already exposes (its own
# positional-argument default), and
# for the same reason: a test-only branch inside production code is worse
# than a parameter. Production passes none of these.
checkout=${CLAUDE_RUNTIME_DEPLOY_CHECKOUT:-@checkout@}
state_root=${CLAUDE_RUNTIME_DEPLOY_STATE:-@stateRoot@}
remote=${CLAUDE_RUNTIME_DEPLOY_REMOTE:-@remote@}
puller="$checkout"/@pullerRelative@

log() { printf 'claude-runtime-deploy: %s\n' "$*"; }

# ── Bootstrap ────────────────────────────────────────────────────────
#
# The one thing the served tree cannot do for itself. Everything after
# this point is the tree's own puller.
if [ ! -e "$checkout/.git" ]; then
  # A non-empty directory that is not a checkout is somebody else's
  # content, or the wreckage of a failed clone. Cloning "into" it would
  # either fail obscurely or, worse, succeed against a tree nobody
  # placed deliberately. Refuse and say which.
  #
  # This refusal cannot be triggered by an ordinary failed tick: git
  # removes a destination directory it created when the clone fails
  # (measured 2026-10-27, non-repo file:// remote → "dest exists: no"),
  # and the vm-base lane asserts it after the offline boot attempt. A
  # clone killed outright (SIGKILL, power loss) can still leave a partial
  # tree, which is why this says the path out loud: the fix is to remove
  # that tree, and the operator should not have to guess which one.
  if [ -e "$checkout" ] && [ -n "$(ls -A "$checkout" 2>/dev/null)" ]; then
    log "$checkout exists, is not a git checkout, and is not empty; refusing to clone over it"
    exit 75
  fi
  log "no checkout at $checkout; cloning $remote"
  # --recurse-submodules because vendor/superpowers and
  # vendor/everything-claude-code are part of the SERVED set: skills
  # resolve through them, so an un-initialised submodule is missing
  # skills rather than a cosmetic gap.
  git clone --recurse-submodules "$remote" "$checkout"
  log "clone complete: $(git -C "$checkout" rev-parse --short HEAD)"
fi

# ── Refuse to exec anything jonathan could have written ──────────────
#
# The whole point of this unit is that the serving tree is not
# influenced by the user whose agents read it. Exec'ing a script out of
# that tree is only safe while the tree's own ownership holds, so check
# it rather than assume it. `-O` is "owned by the effective uid", which
# under User=@deployUser@ is exactly the question worth asking.
if [ ! -f "$puller" ]; then
  log "$puller is missing — the checkout is half-built; refusing"
  exit 75
fi
if [ ! -O "$puller" ] || [ ! -O "$checkout" ]; then
  log "$puller or $checkout is not owned by this unit's user; refusing to execute it"
  exit 75
fi
# Octal rather than the symbolic `%A` string, which is easy to match
# wrongly: 022 is exactly group-write plus other-write, whatever the
# rest of the mode says.
puller_mode=$(stat -c '%a' "$puller")
if [ $((8#$puller_mode & 8#022)) -ne 0 ]; then
  log "$puller is group- or world-writable (mode $puller_mode); refusing to execute it"
  exit 75
fi

# ── Refuse to hand over into a PATH that cannot run the puller ───────
#
# Found by driving this for real in the feature VM, 2026-10-27, and the
# shape of the failure is the reason this check exists rather than a
# comment. With `flock` absent the puller logged
#
#   claude-pull.sh: line 164: flock: command not found
#   claude-pull: another sync/pull run holds the lock; skipping tick
#
# and the unit reported SUCCESS. `flock -n` not found exits 127, the
# puller treats any non-zero as "someone else holds the lock" and exits
# 0, so every tick for the rest of time would have skipped while
# systemd, the health record and `systemctl status` all said fine — the
# exact wrong-content-served-while-green shape this whole split exists
# to prevent, arrived at through a missing binary.
#
# Review then found the same shape a second time, in the puller's offline
# probe: a missing `getent` makes `timeout 5 getent ahosts` fail, which
# that branch reads as "the host is offline" — exit 0, and the
# consecutive-failure counter behind the six-strike alert never written,
# so a broken remote is unreportable. Two instances is why this is a
# list rather than a flock special case.
#
# So the dependencies are pinned in runtimeInputs above, and a future
# regression in that list fails LOUDLY here instead.
for tool in flock getent git python3 sed grep; do
  command -v "$tool" >/dev/null 2>&1 || {
    log "$tool is not on PATH and the puller needs it; refusing rather than reporting a skipped tick"
    exit 75
  }
done

# ── Hand over to the tree's own puller ───────────────────────────────
#
# Fast-forward only, submodule-aware, and it writes the health record
# the SessionStart hook reads. CLAUDE_PULL_UNIT names this unit so the
# record points at the right journal.
export CLAUDE_PULL_REPO="$checkout"
export CLAUDE_PULL_STATE_ROOT="$state_root"
export CLAUDE_PULL_UNIT=claude-runtime-deploy
exec @bash@/bin/bash "$puller"
