# Throwaway agenix material for the klaffat-infra test lane and for the
# feature VM's klaffat overrides.
#
# The real `secrets/klaffat-*.age` files are encrypted to the workstation's HOST
# key, which no test VM has and no test may ever hold. So a lane that
# wants to assert "the secret decrypted, is 0400 root, and the wrapper
# read it" has to bring its own recipient. This derivation mints one at
# build time — a fresh ed25519 identity plus one ciphertext per secret
# encrypted to it — so nothing decryptable by a test ever lands in git.
#
# The identity ends up world-readable in /nix/store. That is fine and
# deliberate: it decrypts nothing but these fixtures, whose plaintexts
# are literal strings visible three lines below.
{ pkgs }:

pkgs.runCommand "klaffat-infra-test-secrets"
{
  nativeBuildInputs = [ pkgs.age pkgs.openssh pkgs.nix ];
} (builtins.readFile ./klaffat-infra-test-secrets.sh)
