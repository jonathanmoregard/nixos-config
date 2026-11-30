# rust-analyzer-devshell: runtime-invocation harness for the language-server
# wrapper home/vscodium.nix points `rust-analyzer.server.path` at
# (home/rust-analyzer-devshell.nix — the exact derivation the editor spawns,
# asserted below via deployedServerPath rather than a copy that can drift).
#
# Not a VM lane: it boots nothing, stubs `nix` and drives the real wrapper
# against fixture trees. Runs in seconds.
#
# The incident it pins down (2026-10-27): a VSCodium started from the desktop
# menu hands rust-analyzer the login PATH, and NixOS has no global compiler,
# so every build script in a Rust workspace failed with
#
#   error: linker `cc` not found
#
# while the project's own `nix develop` had cc, pkg-config and OPENSSL_* all
# along. The fix runs the server inside the workspace's devShell, which puts
# two things at risk that only a harness can hold:
#
#   A. stdout is the LSP transport. A devShell's shellHook writes to stdout
#      (klaffat's prints a toolchain banner), so entering the shell naively
#      corrupts the first frame the editor reads — the editor then reports a
#      protocol error, not a banner. Phase E is that proof: the banner must
#      land on stderr and the server's own stdout must arrive byte-intact.
#   B. the server must always start. The devShell is someone else's flake and
#      can fail to evaluate; an editor with no language server at all is a
#      worse outcome than one without the project's toolchain, so every
#      failure route still execs the pinned server (phases B and D).
#
# Phase A pins the extension's own precondition: it validates the configured
# server by running `<path> --version` before it starts a session and reports
# "Failed to execute ... --version" if that is slow or fails. A capability
# probe has no project to resolve, so it must never pay for a flake
# evaluation — asserted by the stub log staying empty.
#
# Run: nix build .#checks.x86_64-linux.rust-analyzer-devshell -L
{ pkgs, raDevshell, deployedSettings }:

let
  wrapper = "${raDevshell}/bin/rust-analyzer-devshell";
in
pkgs.runCommand "rust-analyzer-devshell"
{
  nativeBuildInputs = [ pkgs.coreutils pkgs.gnugrep pkgs.bash pkgs.jq ];
} (import ../lib/script.nix ./rust-analyzer-devshell.sh {
  deployedSettings = deployedSettings;
  wrapper = wrapper;
  server = raDevshell.server;
})
