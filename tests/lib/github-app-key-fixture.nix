# A throwaway GitHub App private key for test and feature VMs, plus the
# matching public key (for a fake GitHub API to verify JWTs against) and the
# key encrypted to a throwaway age identity (for agenix to open in the VM).
# Everything here is world-readable in /nix/store and authenticates nowhere.
#
#   $out/app.pem             the RSA private key (plaintext)
#   $out/app.pub.pem         its public key
#   $out/id_ed25519          age identity that opens github-app-key.age
#   $out/github-app-key.age  app.pem encrypted to that identity
{ pkgs }:
pkgs.runCommand "github-app-key-fixture"
  { nativeBuildInputs = [ pkgs.age pkgs.openssh pkgs.openssl ]; } (builtins.readFile ./github-app-key-fixture.sh)
