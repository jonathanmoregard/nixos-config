# worktree-sweep: runtime harness for home/worktree-sweep-script.nix, with
# real git fixtures. `gh` is stubbed through SWEEP_GH_BIN because
# writeShellApplication pins the real gh ahead of PATH. SWEEP_EXTRA_LIVE_CWDS
# injects "live" paths because /proc cannot be faked in the nix sandbox; the
# real /proc scan still runs.
#
# Run: nix build .#checks.x86_64-linux.worktree-sweep -L
{ pkgs, sweepScript, deployedExecStart }:

pkgs.runCommand "worktree-sweep-harness"
  {
    inherit deployedExecStart;
    sweep = "${sweepScript}/bin/worktree-sweep";
    nativeBuildInputs = with pkgs; [ bash git jq coreutils gnugrep ];
  } (builtins.readFile ./worktree-sweep-harness.sh)
