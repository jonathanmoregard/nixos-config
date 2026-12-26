# Import with: import ./wait-for-github.nix { inherit pkgs; }
# Tested by tests/wait-for-github.nix.
{ pkgs }:
# wait-for-github <api-url> <budget-seconds>: bounded wait until the API host
# accepts a TCP connection. A calendar timer fires in the same second the user
# manager thaws after suspend, before Wi-Fi reassociates. Always exits 0: when
# the budget runs out the mint runs anyway and reports the real failure.
pkgs.writeShellApplication {
  name = "wait-for-github";
  runtimeInputs = [ pkgs.coreutils pkgs.bash ];
  text = builtins.readFile ./wait-for-github.sh;
}
