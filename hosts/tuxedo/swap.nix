# The swapfile backs up zram: 64 GiB makes it rarer, not unnecessary, since
# microvms and Chrome still burst.
{ ... }:
{
  zramSwap.enable = true;

  # Test VMs override the size in tests/lib/common.nix `node`.
  swapDevices = [{
    device = "/var/lib/swapfile";
    size = 16384;  # MiB
  }];
}
