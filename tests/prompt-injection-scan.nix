# Not a VM lane: drives the built `prompt-injection-scan` with its real
# pinned model inside the build sandbox — which has no network, so a pass
# also proves the scanner never needs to download anything at runtime.
#
# Invariants (the exit code is the whole contract callers branch on):
#   - ordinary tool-argument text is clean (0)
#   - a directive aimed at the reading model is flagged (1)
#   - a payload buried past the model's 512-token window is still flagged
#     (long input is windowed, not truncated)
#   - input the scanner could not read is "unscanned" (2), never clean (0)
{ pkgs }:
pkgs.runCommand "prompt-injection-scan-check" {
  nativeBuildInputs = [ pkgs.prompt-injection-scan pkgs.jq ];
} (import ../lib/script.nix ./prompt-injection-scan-check.sh {
  python3 = pkgs.python3;
  libPrefix = pkgs.python3.libPrefix;
})
