{ pkgs, ... }:
# Kindle USB: keep gvfs (gvfsd-mtp) and udisks from claiming the device so
# calibre's libmtp can open it (otherwise `libusb_claim_interface() ... device
# is busy`).
#
# libmtp's hwdb, imported by 50-udev-default.rules, sets ID_MTP_DEVICE before
# this rule runs, and 69-libmtp.rules then creates the /dev/libmtp-* symlink
# gvfs-mtp-volume-monitor keys on. So this 60- rule unsets ID_MTP_DEVICE only:
# ID_MEDIA_PLAYER must stay, because 70-uaccess.rules grants the user ACL on
# it. MTP_NO_PROBE=1 stops 69-libmtp's fallback mtp-probe from re-tagging the
# device; UDISKS_IGNORE=1 stops udisks2 auto-mounting. A rule in
# services.udev.extraRules (99-local.rules) runs too late.
#
# Matched on product 9981 (Kindle Paperwhite), not on Amazon's vendor ID 1949:
# Kindle Fire tablets share the vendor and need MTP. `ACTION!="remove"` skips
# unplug.
#
# Not testable in a VM; tests/base.nix checks only the installed rule file.
{
  services.udev.packages = [
    (pkgs.writeTextFile {
      name = "60-kindle";
      destination = "/lib/udev/rules.d/60-kindle.rules";
      text = ''
        ACTION!="remove", SUBSYSTEM=="usb", ATTR{idVendor}=="1949", ATTR{idProduct}=="9981", ENV{MTP_NO_PROBE}="1", ENV{UDISKS_IGNORE}="1", ENV{ID_MTP_DEVICE}=""
      '';
    })
  ];
}
