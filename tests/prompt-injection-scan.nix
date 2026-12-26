# Not a VM lane: drives the built `prompt-injection-scan` with its pinned
# model inside the build sandbox, which has no network, so a pass also
# proves the scanner downloads nothing at runtime. The exit code is the
# contract callers branch on: clean 0; flagged 1, also past the model's
# 512-token window; unreadable input 2, never 0.
{ pkgs }:
pkgs.runCommand "prompt-injection-scan-check" {
  nativeBuildInputs = [ pkgs.prompt-injection-scan pkgs.jq ];
} (import ../lib/script.nix ./prompt-injection-scan-check.sh {
  python3 = pkgs.python3;
  libPrefix = pkgs.python3.libPrefix;
})
