# The swapfile backs up zram: 64 GiB makes it rarer, not unnecessary, since
# microvms and Chrome still burst.
{ ... }:
{
  zramSwap.enable = true;

  # Test VMs get none: qemu-vm.nix forces swapDevices = [] (mkVMOverride).
  swapDevices = [{
    device = "/var/lib/swapfile";
    size = 16384;  # MiB
  }];
}
