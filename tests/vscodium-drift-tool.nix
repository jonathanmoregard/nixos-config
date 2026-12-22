# vscodium-drift-tool: behavioural harness for the drift recorder/reporter,
# no VM. Drives the `driftTool` derivation rather than the .py, so the
# wrapper's `python3 -I` reaching json5 is tested too. Cases are in
# vscodium-drift-tool-assertions.py.
#
# Run: nix build .#checks.x86_64-linux.vscodium-drift-tool -L
{ pkgs, driftTool }:

pkgs.runCommand "vscodium-drift-tool"
{
  nativeBuildInputs = [ pkgs.python3 pkgs.coreutils ];
} (import ../lib/script.nix ./vscodium-drift-tool.sh {
  vscodium_drift_tool_assertions_py = ./vscodium-drift-tool-assertions.py;
  driftTool = driftTool;
})
