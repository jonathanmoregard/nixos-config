{ pkgs, ... }:
# libvirt/QEMU for full-OS guests (Windows, other distros) with a real GUI:
# stateful, imperative VMs (qcow2 under /var/lib/libvirt/images, ISO installs,
# virsh XML), unlike microvm.nix's declared NixOS guests.
#
# jonathan is in `kvm` but not `libvirtd`: that group is root for anything
# running as jonathan, agents included (a guest can be handed any host path or
# disk), so qemu:///system asks for his password through polkit.
#
# The Win11 ISO is not in the closure: Microsoft's download URLs are per-session
# and expire, so `win-vm fetch-iso` takes a fresh one (home/win-vm.nix).
{
  virtualisation.libvirtd = {
    enable = true;
    qemu = {
      package = pkgs.qemu_kvm;
      runAsRoot = true;
      # OVMF comes bundled with qemu; swtpm provides the TPM 2.0 that Win11
      # requires.
      swtpm.enable = true;
    };
  };

  virtualisation.spiceUSBRedirection.enable = true;

  programs.virt-manager.enable = true;

  environment.systemPackages = [
    pkgs.virt-viewer
    pkgs.spice-gtk
    pkgs.swtpm
    (import ../../home/win-vm.nix { inherit pkgs; })
  ];

  users.users.jonathan.extraGroups = [ "kvm" ];

  # Persistent VM disks + ISOs live here, written by libvirtd (root) and
  # by `win-vm fetch-iso` through sudo. World-listable so win-vm can
  # check for the ISO and disk without a group.
  systemd.tmpfiles.rules = [
    "d /var/lib/libvirt/images 0755 root root -"
  ];
}
