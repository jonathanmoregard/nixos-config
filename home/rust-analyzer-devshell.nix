# rust-analyzer-devshell — the language server home/vscodium.nix points
# `rust-analyzer.server.path` at, so the editor's analysis runs inside the
# workspace's own nix devShell.
#
# Why it exists. rust-analyzer does not merely parse: it runs cargo, cargo
# runs every build script, and a build script links. This host has no global
# compiler — a project's toolchain lives in that project's devShell — and a
# VSCodium started from the desktop menu hands the server the login PATH. So
# the editor reported, for most of a Rust dependency graph:
#
#   error: linker `cc` not found
#   error: could not compile `serde` (build script)
#
# while `nix develop` in the same checkout had cc, pkg-config, OPENSSL_* and
# the project's rustc all along. Same class as `nix.serverPath` next to it in
# home/vscodium.nix, one layer deeper: nix-ide needed its binary pinned,
# rust-analyzer needs a whole environment.
#
# Three things this file is careful about, each pinned by a phase of
# tests/rust-analyzer-devshell.nix:
#
#   1. stdout is the LSP transport. A devShell's shellHook writes to stdout —
#      klaffat's prints a toolchain banner — so entering the shell naively
#      corrupts the first frame and the editor reports a protocol error. The
#      real stdout is parked on fd 3 across `nix develop` and handed to the
#      server only once the hook has run; the hook's own chatter lands on
#      stderr, which is where the editor's output channel reads from.
#
#   2. The server always starts. The devShell belongs to someone else's
#      flake and can fail to evaluate, go offline, or not exist. An editor
#      with no language server is worse than one without the project's
#      toolchain, so every failure route still execs the pinned server and
#      says so on stderr. The capability probe runs BEFORE the session
#      because once the server owns stdio there is no way back.
#
#   3. `--version` costs nothing. The extension validates a configured
#      server path by running it with --version before starting a session
#      and reports "Failed to execute ... --version" when that is slow or
#      fails; a capability probe has no project to resolve, so it must not
#      evaluate a flake. This is also why the session runs THIS pinned
#      server rather than whatever rust-analyzer the devShell happens to
#      carry: the version the extension validated is then the version it
#      talks to, and a project pinning an old nixpkgs cannot hand the
#      extension a server it refuses to drive.
#
# The devShell supplies the environment — cc, pkg-config, OPENSSL_*, the
# project's rustc and its sccache wrapper — which is the whole point.
#
# Two directories, deliberately kept apart. `nix develop` runs the shellHook
# in the CALLER's directory, not the flake root, and hooks write there:
# klaffat's does `mkdir -p data`, and its .gitignore entry for that is
# root-anchored (`/data/`). Entering from a crate subdirectory therefore left
# an untracked `crates/<x>/data` behind on every server start. So the shell is
# entered from the flake root, where a hook expects to be, and the server is
# handed its original directory back before it execs.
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
