# signal-expiry: runtime-invocation harness for overlays/signal-expiry.nix.
#
# Drives the EXACT deployed `check-signal-expiry` bytes (via its `--asar`
# form) against crafted app.asar fixtures. The flake-ref form can't run in
# a build sandbox — it shells out to `nix build` — but every line of the
# parsing and classification logic is shared, and that parsing is the part
# that can silently go wrong.
#
# What the 2026-08-08 incident taught, and what each case below pins:
#
#   - Signal embeds SEVERAL `buildExpiration` occurrences; the source
#     default is 0. Taking the first match yields a 1970 expiry, which
#     would make the update workflow open a bump PR every single week
#     forever. The real deadline is the MAX.
#   - An already-expired build must still MEASURE (exit 0, negative
#     days_left). That is precisely the state the tool exists to detect;
#     if it errored out there, the workflow would go silent at the exact
#     moment it matters.
#   - A genuinely unreadable expiry must FAIL LOUD (exit 1), never be
#     silently reported as 0 days — a false "expiring now" would trigger
#     an unnecessary whole-nixpkgs bump PR.
#
# Run: nix build .#checks.x86_64-linux.signal-expiry -L
{ pkgs, checkScript }:

pkgs.runCommand "signal-expiry-harness"
  {
    nativeBuildInputs = with pkgs; [ bash coreutils gnugrep ];
  } (import ../lib/script.nix ./signal-expiry-harness.sh {
    checkScript = checkScript;
  })
