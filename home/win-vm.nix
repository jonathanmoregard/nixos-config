{ pkgs }:

# win-vm: CLI wrapper around libvirt/virt-install for the Windows 11 test VM.
# Microsoft's ISO URL is per-session and expires, so this does not scrape it:
# pass a fresh URL from https://www.microsoft.com/software-download/windows11
# to `win-vm fetch-iso <url>`, then run `win-vm create`.
pkgs.writeShellApplication {
  name = "win-vm";
  runtimeInputs = with pkgs; [
    libvirt
    virt-viewer
    curl
    coreutils
    qemu_kvm
  ];
  text = builtins.readFile ./win-vm.sh;
}
