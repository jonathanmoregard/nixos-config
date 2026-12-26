# Runs the add-secret wrapper (home/add-secret.nix) in a cheap runCommand, using
# the exact derivation the primary host puts on PATH (deployedBin).
# Not covered: `nix eval`, `agenix-rekey rekey`, git commit/push/gh pr create,
# and the working-Wayland clipboard branch, which needs a compositor.
#
# Run: nix build .#checks.x86_64-linux.add-secret-smoke -L
{ pkgs, addSecretPkg, deployedBin }:

pkgs.runCommand "add-secret-smoke"
  {
    inherit deployedBin;
    tool = "${addSecretPkg}/bin/add-secret";
    nativeBuildInputs = with pkgs; [ bash coreutils git gnugrep gnused age openssh util-linux xorg-server xclip ];
  } (builtins.readFile ./add-secret-smoke.sh)
