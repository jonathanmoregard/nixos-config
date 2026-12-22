# Dell Latitude 7440 — the machine half of the daily driver. Everything
# hardware-neutral lives in profiles/workstation/; this file keeps only
# what is tied to this laptop's hardware and identity.
{ ... }:
{
  imports = [
    ./hardware-configuration.nix
    ./swap.nix
    ../../profiles/workstation
    ../../modules/nixos/dell-latitude-7440.nix
  ];

  networking.hostName = "dellan";

  # 12 threads; the shared defaults are sized for tuxedo. Remove when Dellan is
  # retired.
  services.buildCoordination = {
    maxJobs = 1;
    cores = 4;
  };

  # Tuxedo's user key, so the successor can reach this laptop while both
  # run in parallel. Remove when Dellan is retired.
  users.users.jonathan.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINy+08a1zu6ndn5RQ5TDV2uNrXJ+4lPmlcmmWXI8XH/8 jonathan@tuxedo"
  ];

  # agenix-rekey: hostPubkey is dellan's SSH host key. Secrets are encrypted to
  # the master identity (modules/nixos/agenix-rekey-common.nix), and `nix run
  # .#agenix-rekey.x86_64-linux.rekey` re-encrypts them into
  # secrets/rekeyed/dellan/ for this key.
  age.rekey.hostPubkey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJNvaYqBU7k/iTKPHcfVGYz5WJNVWnf0t26SX6Y7SZ0e root@dellan";
  age.rekey.localStorageDir = ../../secrets/rekeyed/dellan;
}
