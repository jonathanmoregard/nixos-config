# Read a shell script kept in its own .sh file and fill its @name@ placeholders.
#
#   text = import ../lib/script.nix ./foo.sh {
#     jq = pkgs.jq;            # @jq@ in foo.sh -> /nix/store/…-jq
#     port = toString cfg.port;
#   };
#
# Scripts live in .sh files rather than '' strings so editors and GitHub
# highlight and lint them as shell. Each value is interpolated exactly like
# ${...} in an inline '' string (derivations become store paths, paths are
# copied to the store), so a script reads back as the same string the inline
# version was. Pure evaluation: no import-from-derivation.
#
# Placeholders and vars must match both ways, or evaluation stops: a var with
# no @var@ in the script, or an @word@ left in the script that no var fills
# (a misspelled or forgotten placeholder).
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
