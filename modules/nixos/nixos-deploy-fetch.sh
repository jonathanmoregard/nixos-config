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
# Bound every network op so a stalled TCP/ssh connection (DNS
# hang, half-open socket, GitHub blip) ABORTS instead of wedging
# the deploy forever while root holds the deploy flock. Incident
# 2026-06-14: a fetch stall left nixos-deploy "activating" for 17h,
# and every later timer tick hit `flock -n` and silently no-op'd.
# ConnectTimeout caps the handshake; ServerAlive* tears down a
# connection that goes silent mid-transfer (3 missed 15s probes ->
# abort). StrictHostKeyChecking=yes against the pinned github.com
# keys (programs.ssh.knownHosts below).
export GIT_SSH_COMMAND=@gitSshCommand@
# Belt-and-braces over the keepalives: bound the whole fetch.
if ! timeout 120 git --git-dir="$repo" fetch --quiet --no-tags \
    @remote@ \
    @heads_branch@; then
  echo "git fetch failed or timed out (120s)"
  exit 1
fi
