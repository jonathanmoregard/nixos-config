# Read a shell script kept in its own .sh file and fill its @name@ placeholders.
#
#   text = import ../lib/script.nix ./foo.sh {
#     jq = pkgs.jq;            # @jq@ in foo.sh -> /nix/store/…-jq
#     port = toString cfg.port;
#   };
#
# Scripts live in .sh files so editors and GitHub highlight and lint them as
# shell. Values interpolate like ${...} in a '' string: derivations become
# store paths, paths are copied to the store. Pure evaluation, no IFD.
#
# Evaluation stops on a var with no @var@ in the script, or an @word@ in the
# script that no var fills.
path: vars:
let
  names = builtins.attrNames vars;
  text = builtins.readFile path;
  unused = builtins.filter (n: builtins.length (builtins.split "@${n}@" text) == 1) names;
  # Blank out each filled placeholder, then look for any @word@ still there.
  blanked = builtins.replaceStrings (map (n: "@${n}@") names) (map (_: "") names) text;
  unfilled = builtins.filter builtins.isList (builtins.split "(@[A-Za-z_][A-Za-z0-9_]*@)" blanked);
in
if unused != [ ] then
  throw "${toString path}: no @${builtins.head unused}@ placeholder for var `${builtins.head unused}`"
else if unfilled != [ ] then
  throw "${toString path}: placeholder ${builtins.head (builtins.head unfilled)} has no var"
else
  builtins.replaceStrings (map (n: "@${n}@") names) (map (n: "${vars.${n}}") names) text
