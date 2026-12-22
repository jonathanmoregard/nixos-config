# Test-only HM entrypoint for vm-kitty. jonathan.nix supplies what the test and
# the scripts expect on PATH (jq, p10k shell init, nodejs/python).
{ ... }:
{
  imports = [
    ./_test-base.nix
    ./jonathan.nix
    ./kitty.nix
  ];
}
