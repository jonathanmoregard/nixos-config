{ ... }:
# TODO(nixos-migration): replace Docker with Firecracker via microvm.nix, so a
# container escape cannot reach the host kernel. microvm.nix declares per-VM
# modules, so docker pull and compose workflows need replacements.
{
  virtualisation.docker.enable = true;
  users.users.jonathan.extraGroups = [ "wheel" "networkmanager" "docker" ];
}
