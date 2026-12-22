# Swap + zram for dellan: without swap, a memory burst (several Claude
# sessions, microvms, Chrome) goes straight to the OOM killer.
#
# zram first: compressed in-RAM swap for the hot working set, at the NixOS
# defaults. The disk swapfile is the backstop when zram fills; it sits on the
# encrypted root, so swapped pages are encrypted too.
{ ... }:
{
  zramSwap.enable = true;

  # Test VMs override this in tests/lib/common.nix: their disk cannot fit it.
  swapDevices = [{
    device = "/var/lib/swapfile";
    size = 16384;  # MiB
  }];
}
