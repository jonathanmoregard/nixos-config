set -euo pipefail
umask 077
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_TERMINAL_PROMPT=0
export HOME=@fetchStateDir@
export GIT_SSL_CAINFO=/etc/ssl/certs/ca-bundle.crt
repo=@stagingRepo@
if [ ! -e "$repo/HEAD" ]; then
  git init --quiet --bare "$repo"
fi
# Bound every network op so a stalled connection aborts instead of wedging the
# deploy while root holds its flock. ConnectTimeout caps the handshake;
# ServerAlive* drops a connection after three silent 15s probes.
# StrictHostKeyChecking=yes against the pinned github.com keys
# (programs.ssh.knownHosts).
export GIT_SSH_COMMAND=@gitSshCommand@
# Belt-and-braces over the keepalives: bound the whole fetch.
if ! timeout 120 git --git-dir="$repo" fetch --quiet --no-tags \
    @remote@ \
    @heads_branch@; then
  echo "git fetch failed or timed out (120s)"
  exit 1
fi
