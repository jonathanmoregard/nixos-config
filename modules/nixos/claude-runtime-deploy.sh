# 0755/0644 throughout: claude-runtime-links.service runs as @consumer@ and its
# `-e` tests traverse this path, so a 0750 directory under @runtimeRoot@ makes
# the projection look half-built and the links unit refuse with exit 75.
umask 022

# No global git config, credential prompts or inherited HOME; the puller gets
# everything it needs explicitly.
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_TERMINAL_PROMPT=0
export HOME=@runtimeRoot@

# A service has no CA bundle in its environment, and git over HTTPS needs one.
export GIT_SSL_CAINFO=/etc/ssl/certs/ca-bundle.crt

# Overridable so the vm-base test drives this script against a local file://
# repository. Production passes none of these.
checkout=${CLAUDE_RUNTIME_DEPLOY_CHECKOUT:-@checkout@}
state_root=${CLAUDE_RUNTIME_DEPLOY_STATE:-@stateRoot@}
remote=${CLAUDE_RUNTIME_DEPLOY_REMOTE:-@remote@}
puller="$checkout"/@pullerRelative@

log() { printf 'claude-runtime-deploy: %s\n' "$*"; }

# Bootstrap: the one thing the served tree cannot do for itself.
if [ ! -e "$checkout/.git" ]; then
  # A non-empty directory that is not a checkout is someone else's content or a
  # clone killed outright (git removes the directory of a clone that merely
  # fails). Refuse, naming the path to remove.
  if [ -e "$checkout" ] && [ -n "$(ls -A "$checkout" 2>/dev/null)" ]; then
    log "$checkout exists, is not a git checkout, and is not empty; refusing to clone over it"
    exit 75
  fi
  log "no checkout at $checkout; cloning $remote"
  # Submodules are part of the served set: skills resolve through them.
  git clone --recurse-submodules "$remote" "$checkout"
  log "clone complete: $(git -C "$checkout" rev-parse --short HEAD)"
fi

# Exec'ing from the tree is only safe while its ownership holds. `-O` is
# "owned by the effective uid", here @deployUser@.
if [ ! -f "$puller" ]; then
  log "$puller is missing — the checkout is half-built; refusing"
  exit 75
fi
if [ ! -O "$puller" ] || [ ! -O "$checkout" ]; then
  log "$puller or $checkout is not owned by this unit's user; refusing to execute it"
  exit 75
fi
# Octal, not the symbolic %A string: 022 is group-write plus other-write,
# whatever else the mode says.
puller_mode=$(stat -c '%a' "$puller")
if [ $((8#$puller_mode & 8#022)) -ne 0 ]; then
  log "$puller is group- or world-writable (mode $puller_mode); refusing to execute it"
  exit 75
fi

# A missing tool reads as success downstream: without flock (exit 127) the
# puller assumes another run holds the lock and exits 0, and without getent its
# offline probe reports offline and skips the fetch-failure alert. Fail here.
for tool in flock getent git python3 sed grep; do
  command -v "$tool" >/dev/null 2>&1 || {
    log "$tool is not on PATH and the puller needs it; refusing rather than reporting a skipped tick"
    exit 75
  }
done

# The puller fast-forwards, updates submodules and writes the health record the
# SessionStart hook reads; CLAUDE_PULL_UNIT points that record at this unit.
export CLAUDE_PULL_REPO="$checkout"
export CLAUDE_PULL_STATE_ROOT="$state_root"
export CLAUDE_PULL_UNIT=claude-runtime-deploy
exec @bash@/bin/bash "$puller"
