# automerge-bot-pr: runtime-invocation harness for
# scripts/automerge-bot-pr.sh, the merge step of both updater workflows.
#
# The updater App skips owner review, so this script is the line between
# "a bump the App wrote merges on green" and "anyone's push merges
# unreviewed". The harness runs the exact script against a stubbed `gh`
# and asserts each refusal, plus the stale-PR alarm.
#
# Run: nix build .#checks.x86_64-linux.automerge-bot-pr -L
{ pkgs, mergeScript }:

pkgs.runCommand "automerge-bot-pr-harness"
  {
    nativeBuildInputs = with pkgs; [ bash coreutils gnugrep ];
  } (import ../lib/script.nix ./automerge-bot-pr-harness.sh {
    inherit mergeScript;
  })
