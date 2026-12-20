{ config, lib, pkgs, ... }:
# Builds each microVM's store disk on the host before the VM starts, for every
# declarative VM whose guest points `microvm.storeDisk` under `dir`.
#
# microvm.nix builds that image as a derivation with allowSubstitutes = false,
# so no machine ever downloads it, yet the runner put it in the host closure
# and every cachix push uploaded it (1-1.6 GB per VM per guest change). As
# root-owned state here it is in no closure. Not under /var/lib/microvms/<vm>:
# that directory is writable by the microvm user qemu runs as.
let
  dir = "/var/lib/microvm-store-disks";

  # Upstream's multi-threaded mkfs.erofs, as microvm.nix builds the image with.
  erofs-utils = pkgs.erofs-utils.overrideAttrs (attrs: {
    configureFlags = attrs.configureFlags ++ [ "--enable-multithreading" ];
  });

  builder = pkgs.writeShellApplication {
    name = "microvm-store-disk";
    runtimeInputs = [ pkgs.bubblewrap erofs-utils pkgs.util-linux pkgs.coreutils pkgs.gnugrep ];
    text = builtins.readFile ./microvm-store-disk.sh;
  };

  guestOf = vm: vm.config.config;
  runtimeVms = lib.filterAttrs (_: vm:
    vm.config != null
    && (guestOf vm).microvm.storeOnDisk
    && (guestOf vm).microvm.storeDiskType == "erofs"
    && lib.hasPrefix "${dir}/" (toString (guestOf vm).microvm.storeDisk)
  ) config.microvm.vms;

  # Exactly the contents microvm.nix's store-disk.nix puts in the image, from
  # the guest's own pkgs: the guest's kernel command line names this very
  # closureInfo (regInfo=...), so it must be the same store path.
  closureOf = vm:
    let
      guest = guestOf vm;
      gpkgs = vm.config.pkgs;
    in
    gpkgs.writeClosure (
      [ guest.system.build.toplevel ]
      ++ lib.optional guest.nix.enable (gpkgs.closureInfo { rootPaths = [ guest.system.build.toplevel ]; })
    );
in
{
  systemd.tmpfiles.rules = lib.optional (runtimeVms != { }) "d ${dir} 0755 root root -";

  systemd.services = lib.mapAttrs' (name: vm:
    let guest = guestOf vm; in
    lib.nameValuePair "microvm-store-disk-${name}" {
      description = "Build the store disk of MicroVM '${name}'";
      before = [ "microvm@${name}.service" ];
      requiredBy = [ "microvm@${name}.service" ];
      unitConfig.RequiresMountsFor = [ dir ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.escapeShellArgs ([
          (lib.getExe builder) (closureOf vm) (toString guest.microvm.storeDisk)
        ] ++ guest.microvm.storeDiskErofsFlags);
      };
    }) runtimeVms;
}
