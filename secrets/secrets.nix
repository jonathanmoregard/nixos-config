# agenix rules for the secrets encrypted directly to a host key, so that
# jonathan, the user AI agents run as, cannot decrypt them. Every other .age file
# here is managed by agenix-rekey (modules/nixos/agenix-rekey-common.nix) and must
# not be listed: a rules entry would let `agenix -e` re-encrypt it under the
# wrong scheme.
#
# Edit from this directory, since agenix resolves paths relative to this file:
#   cd <checkout>/secrets
#   sudo agenix -i /etc/ssh/ssh_host_ed25519_key -e github-app-key.age
# `-i` goes before `-e`, which takes the next token as the file to edit.
let
  # Same value as `age.rekey.hostPubkey` in hosts/tuxedo/default.nix.
  tuxedo-host = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIO87IyCf5NBoDUYvRmjqmqa4bB02YItZu3RgeJ/JHgyu root@tuxedo";
in
{
  # The GitHub App private key (modules/nixos/github-app-broker), for tuxedo, the
  # one host that runs agents: readable there by the github-app user only, so
  # agents get tokens through its sockets, never the key. To rotate: new key in
  # the App's settings, re-encrypt with the header's command, delete the old one.
  "github-app-key.age".publicKeys = [ tuxedo-host ];
}
