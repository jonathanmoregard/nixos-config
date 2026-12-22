# rust-analyzer-devshell: runtime harness for the language-server wrapper
# home/vscodium.nix points `rust-analyzer.server.path` at
# (home/rust-analyzer-devshell.nix). No VM: it stubs `nix` and drives the
# real wrapper against fixture trees. The wrapper runs the server inside the
# workspace's devShell, because a VSCodium started from the desktop menu has
# no compiler on PATH; when that shell fails the pinned server still starts,
# since no language server is worse than one without the toolchain.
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
