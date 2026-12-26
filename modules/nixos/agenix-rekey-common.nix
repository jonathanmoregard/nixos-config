# Shared agenix-rekey master identities and storage, imported by every host
# that owns rekey-managed secrets; hostPubkey and localStorageDir are per host.
#
# identity is a runtime path string: a Nix path would copy the private key into
# the store. storageMode "local" commits each host's rekeyed ciphertext under
# secrets/rekeyed/<host>/, which only that host's key decrypts.
{ ... }:
{
  age.rekey = {
    masterIdentities = [
      {
        identity = "/home/jonathan/.ssh/id_ed25519";
        pubkey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINT9HeHhu82OoNsAHe/QAh116pSEANuZUr1h5m8R8kpp jonathan@dellan";
      }
      # Each workstation holds its own key at the same path. Sources are encrypted
      # to both, so either laptop can rekey or add secrets.
      {
        identity = "/home/jonathan/.ssh/id_ed25519";
        pubkey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINy+08a1zu6ndn5RQ5TDV2uNrXJ+4lPmlcmmWXI8XH/8 jonathan@tuxedo";
      }
    ];
    storageMode = "local";
  };
}
