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
# Every var must appear in the script: an unused one is a stale or misspelled
# placeholder, and evaluation stops on it.
path: vars:
let
  names = builtins.attrNames vars;
  text = builtins.readFile path;
  unused = builtins.filter (n: builtins.length (builtins.split "@${n}@" text) == 1) names;
in
if unused != [ ] then
  throw "${toString path}: no @${builtins.head unused}@ placeholder for var `${builtins.head unused}`"
else
  builtins.replaceStrings (map (n: "@${n}@") names) (map (n: "${vars.${n}}") names) text
