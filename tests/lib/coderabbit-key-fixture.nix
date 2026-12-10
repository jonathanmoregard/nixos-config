# A throwaway CodeRabbit API key for the vm-coderabbit-broker lane, encrypted
# to a throwaway age identity so agenix can open it in the VM. Everything
# here is world-readable in /nix/store and authenticates nowhere.
#
#   $out/identity                  age identity that opens the ciphertext
#   $out/key.txt                   the plaintext key the fake API expects
#   $out/coderabbit-broker-key.age key.txt encrypted to that identity
{ pkgs }:
pkgs.runCommand "coderabbit-key-fixture" { nativeBuildInputs = [ pkgs.age ]; } ''
  mkdir -p "$out"
  age-keygen -o "$out/identity" 2>/dev/null
  printf '%s' 'cr-vm-fixture-0123456789abcdef' > "$out/key.txt"
  age -r "$(age-keygen -y "$out/identity")" -o "$out/coderabbit-broker-key.age" "$out/key.txt"
''
