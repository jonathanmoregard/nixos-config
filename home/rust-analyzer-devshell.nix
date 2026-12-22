# rust-analyzer-devshell: the server path home/vscodium.nix sets, so analysis
# runs inside the workspace's nix devShell. rust-analyzer runs cargo and build
# scripts, which link, and this host has no global compiler.
#
# Constraints, each pinned by tests/rust-analyzer-devshell.nix:
#   1. stdout is the LSP transport and a shellHook may print to it, so the
#      real stdout waits on fd 3 until the hook has run.
#   2. The server always starts: every devShell failure still execs the
#      pinned server and says so on stderr.
#   3. --version evaluates no flake: the extension probes the path with it.
#      The pinned server also runs inside the shell, so the version the
#      extension validated is the one it talks to.
#
# The shell is entered from the flake root, where hooks expect to run (they
# write relative paths), and the server gets the editor's directory back.
{ pkgs }:
let
  server = pkgs.rust-analyzer;
in
(pkgs.writeShellApplication {
  name = "rust-analyzer-devshell";
  runtimeInputs = [ pkgs.coreutils pkgs.bash pkgs.nix ];
  text = import ../lib/script.nix ./rust-analyzer-devshell.sh {
    server = server;
  };
}).overrideAttrs (old: {
  # The harness compares the server's wrapped stdout against an unwrapped
  # run of the same binary, so it needs the one this wrapper pins.
  passthru = (old.passthru or { }) // { inherit server; };
})
