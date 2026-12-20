# agenix rules for the host-key-only secrets: the GitHub App key.
#
# Only `github-app-key.age` lives here. Every OTHER `.age` file in
# this directory is managed by agenix-rekey (see
# modules/nixos/agenix-rekey-common.nix): its source is encrypted to
# jonathan's USER key and `agenix rekey` produces the per-host copies in
# secrets/rekeyed/<host>/. Those must not be listed here — a rules entry
# would invite `agenix -e` to re-encrypt them under the wrong scheme.
#
# These secrets are deliberately outside that scheme. They are
# encrypted directly to a HOST key, so jonathan — the principal an AI
# agent runs as — cannot decrypt them: a rekey-managed copy would be one
# `age -d` away from every agent.
#
# ── Editing a secret ──────────────────────────────────────────────────
#
# agenix resolves the paths below relative to the rules file, so run it
# from THIS directory, as root, with the host key as the identity:
#
#   cd <checkout>/secrets
#   sudo agenix -i /etc/ssh/ssh_host_ed25519_key -e github-app-key.age
#
# `-i` BEFORE `-e`: agenix's `-e` consumes the next token as the file to
# edit, so `-e -i KEY FILE` opens a file literally named `-i`. (`sudo`
# because /etc/ssh/ssh_host_ed25519_key is root-only — which is the entire
# point.)
let
  # tuxedo's SSH host key — same value as `age.rekey.hostPubkey` in
  # hosts/tuxedo/default.nix.
  tuxedo-host = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO87IyCf5NBoDUYvRmjqmqa4bB02YItZu3RgeJ/JHgyu root@tuxedo";
in
{
  # The GitHub App private key (modules/nixos/github-app-broker): readable on
  # the host by the github-app user only, so agents (jonathan) get tokens
  # and the GitHub MCP through its sockets and never the key. Tuxedo only:
  # it is the one host that runs agents. Rotating: generate a new key in the
  # App's settings, then from THIS directory
  #   sudo agenix -i /etc/ssh/ssh_host_ed25519_key -e github-app-key.age
  # and delete the old key in GitHub.
  "github-app-key.age".publicKeys = [ tuxedo-host ];
}
