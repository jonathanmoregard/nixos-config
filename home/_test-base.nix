# Minimum HM globals for the test-only entrypoints (home/_test-<lane>.nix),
# without home/jonathan.nix's toolchain closure.
{ ... }:
{
  home.username = "jonathan";
  home.homeDirectory = "/home/jonathan";
  home.stateVersion = "25.11";
  programs.home-manager.enable = true;
}
