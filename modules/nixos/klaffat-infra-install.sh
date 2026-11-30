@rootOnlyPreamble@
@mirrorLib@

if [ "$#" -ne 1 ]; then
  echo "klaffat-infra-install: usage: sudo klaffat-infra-install <ip>" >&2
  echo "klaffat-infra-install: the install is confirmed at the terminal by typing 'install <ip>'." >&2
  exit 2
fi
ip="$1"

# An IP ADDRESS, strictly. The first draft accepted any string of
# hex digits, dots and colons, which admits `cafe.beef` and `dead` —
# resolvable hostnames — and this wrapper hands the target the demo
# host's private SSH key via --extra-files. So: a dotted quad whose
# octets are ≤ 255, or an IPv6 literal (hex and colons only, at
# least two colons, no dots — a hostname cannot contain a colon).
ip_ok=0
if [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
  ip_ok=1
  for _o in "${BASH_REMATCH[@]:1}"; do
    if (( 10#$_o > 255 )); then
      ip_ok=0
    fi
  done
elif [[ "$ip" =~ ^[0-9a-fA-F:]+$ && "$ip" == *:*:* ]]; then
  ip_ok=1
fi
if [ "$ip_ok" -ne 1 ]; then
  echo "klaffat-infra-install: '$ip' is not an IP address — refusing." >&2
  exit 2
fi

# --- the SAME provenance gate as klaffat-infra: root's mirror,
#     main's tip as the server has it. This wrapper is the more
#     dangerous of the two — it hands root on a fresh server, plus
#     the demo host's private SSH identity, to whatever it builds.
mirror_sync
rev="$(mirror_main_tip)"
echo "klaffat-infra-install: @repoRemoteUrl@ main @ $rev" >&2

# THE FLAKEREF NAMES THE COMMIT, IN ROOT'S MIRROR.
#
# A bare path flakeref builds the WORKING TREE, uncommitted edits
# included (measured on nix 2.34.8), and a `git+file://` flakeref
# into the founder's checkout would have root's nix run git inside
# a repository jonathan configures. `git+file://<mirror>?rev=<sha>`
# is neither: both the app AND the system being installed come out
# of root's own repository at the commit the server called main.
#
# Computed HERE, before the confirmation below, because the founder
# is asked to approve exactly what is about to be built and where.
flakeref="git+file://@mirrorDir@?rev=$rev&allRefs=1"

# --- the TARGET is confirmed at the terminal, the way destroy is.
#
# This wrapper stages the demo host's PRIVATE ssh identity and hands
# it, with root on a fresh machine, to whatever answers at the
# address in argv. The IP validation above proves the argument is an
# address; it cannot prove it is the RIGHT address, and until round 7
# nothing else asked. One sudo password plus one wrong octet — or one
# address an agent chose — shipped the demo host's key to a machine
# of someone else's choosing, silently.
#
# So: /dev/tty, which no pipe can supply (`yes | sudo
# klaffat-infra-install …` cannot answer it), the literal IP retyped,
# and nothing read or staged before the answer. No controlling
# terminal — a cron job, a systemd unit, an agent-spawned shell —
# means no confirmation is possible, so the run is refused.
if ! { exec 3<>/dev/tty; } 2>/dev/null; then
  gate_refuse "installing ships the demo host's private SSH key to root@$ip and there is no terminal to confirm at — refusing."
fi
{
  echo
  echo "klaffat-infra-install: this INSTALLS klaffat-demo onto root@$ip,"
  echo "klaffat-infra-install: and ships the demo host's PRIVATE ssh identity to it."
  echo "klaffat-infra-install: @repoRemoteUrl@ main @ $rev"
  echo "klaffat-infra-install: flakeref $flakeref"
  printf "klaffat-infra-install: type exactly 'install %s' to proceed: " "$ip"
} >&3
IFS= read -r _confirm <&3 || _confirm=""
exec 3>&-
if [ "$_confirm" != "install $ip" ]; then
  gate_refuse "install not confirmed — refusing."
fi

hostkey="@secretPath@"
if [ ! -r "$hostkey" ]; then
  echo "klaffat-infra-install: cannot read $hostkey — is the agenix secret provisioned?" >&2
  exit 3
fi

# --extra-files staging dir, on tmpfs. /run is root-writable tmpfs
# on NixOS whether or not root has a runtime dir (sudo does not
# create /run/user/0), so the private half of the demo host's SSH
# identity never touches a disk and the trap's rm is the whole
# cleanup — nothing to shred, nothing left in a journal. Never
# /tmp, never the on-disk state dir.
EXTRA="$(mktemp -d /run/klaffat-extra-files.XXXXXXXX)"
trap 'rm -rf -- "$EXTRA"' EXIT

install -d -m 0755 "$EXTRA/etc" "$EXTRA/etc/ssh"
install -m 0600 "$hostkey" "$EXTRA/etc/ssh/ssh_host_ed25519_key"
ssh-keygen -y -f "$EXTRA/etc/ssh/ssh_host_ed25519_key" \
  > "$EXTRA/etc/ssh/ssh_host_ed25519_key.pub"
chmod 0644 "$EXTRA/etc/ssh/ssh_host_ed25519_key.pub"

echo "klaffat-infra-install: installing klaffat-demo onto root@$ip" >&2
echo "klaffat-infra-install: flakeref $flakeref" >&2
if [ -z "${SSH_AUTH_SOCK-}" ]; then
  echo "klaffat-infra-install: SSH_AUTH_SOCK is not set — root has no key of its own; run ssh-add for the key the server authorises (see the sudo rule: it keeps SSH_AUTH_SOCK for this command)." >&2
fi
# No `exec`: the EXIT trap above must still fire to remove $EXTRA.
#
# `--extra-experimental-features 'nix-command flakes'` for the same
# reason klaffat-publish passes it on every one of its four nix
# calls: a flakeref only resolves with those features on, and taking
# them from the system-wide nix.settings would make the most
# privileged step in this module — root installing a fresh machine —
# depend on configuration nothing here declares.
rc=0
nix --extra-experimental-features 'nix-command flakes' \
  run "$flakeref#nixos-anywhere" -- \
  --extra-files "$EXTRA" \
  --flake "$flakeref#klaffat-demo" \
  "root@$ip" || rc=$?
exit "$rc"
