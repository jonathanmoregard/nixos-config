# signal-expiry: runtime harness for overlays/signal-expiry.nix. Drives the
# deployed `check-signal-expiry` (its `--asar` form) against crafted app.asar
# fixtures; the flake-ref form shells out to `nix build` and cannot run in a
# build sandbox, but shares all of the parsing.
#
#   - Signal embeds several `buildExpiration` values and the source default
#     is 0, so the real deadline is the max; the first match would be 1970
#     and open a bump PR every week.
#   - An already-expired build must still measure (exit 0, negative
#     days_left): that is the state the tool exists to detect.
#   - An unreadable expiry must fail loud (exit 1), never read as 0 days,
#     which would trigger an unneeded nixpkgs bump PR.
#
# Run: nix build .#checks.x86_64-linux.signal-expiry -L
{ pkgs, checkScript }:

pkgs.runCommand "signal-expiry-harness"
  {
    nativeBuildInputs = with pkgs; [ bash coreutils gnugrep ];
  } (import ../lib/script.nix ./signal-expiry-harness.sh {
    checkScript = checkScript;
  })
