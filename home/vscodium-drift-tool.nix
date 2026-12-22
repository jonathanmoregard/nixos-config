# `python3 -I` (isolated mode) ignores PYTHONPATH, the cwd and user
# site-packages, so json5 must come from the interpreter's withPackages closure
# and a stray json5.py beside the script cannot shadow it.
{ pkgs }:
let
  python = pkgs.python3.withPackages (ps: [ ps.json5 ]);
in
pkgs.writeShellApplication {
  name = "vscodium-drift-tool";
  runtimeInputs = [ python ];
  text = ''
    exec ${python}/bin/python3 -I ${./vscodium-drift-tool.py} "$@"
  '';
}
