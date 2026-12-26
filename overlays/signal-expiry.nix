# Signal Desktop refuses to connect once its `buildExpiration` passes (shown as
# "failed to connect to server"). Signal stays the nixpkgs build; what is
# automated is nixpkgs staleness: measure Signal's remaining runway and bump
# nixpkgs when it runs short (.github/workflows/update-signal.yml).
#
# Observed 2026-08-08: nixpkgs was pinned at 2026-05-15, shipping
# signal-desktop 8.8.0, whose 90-day window had closed. Signal was
# unusable on dellan until nixpkgs was bumped (8.21.0).
#
# We do NOT repackage Signal here. signal-desktop
# is a real nixpkgs electron build whose expression changes across releases,
# so pinning our own version would mean maintaining that build. Instead we
# keep Signal from nixpkgs and treat *nixpkgs staleness* as the thing to
# automate: measure Signal's remaining runway, and bump nixpkgs when it
# runs short.
#
# `buildExpiration` is embedded as epoch-milliseconds in Signal's
# config/production.json inside app.asar, and is exactly
# `buildCreation + 90 days`. Reading it from the built package is the only
# fully local way to know the real deadline — the version string alone
# doesn't tell you when it was cut.
#
# Consumed by .github/workflows/update-nixpkgs.yml (its expiry guard).
final: prev:
{
  #   check-signal-expiry [flake-ref]     measure <flake-ref>'s locked
  #                                       signal-desktop (default: `.`)
  #   check-signal-expiry --asar <path>   measure a specific app.asar, such
  #                                       as the installed one (the form
  #                                       tests/signal-expiry.nix drives)
  #
  # key=value lines on stdout for CI, a human line on stderr. Exit 0 whenever
  # the measurement succeeded, an already-expired build included; 1 only when
  # the expiry could not be read.
  #
  # writeShellScriptBin, not writeShellApplication: grep/sed/date/nix come from
  # the caller's PATH, so this builds on a GitHub runner even when the nixpkgs
  # revision is ahead of the binary cache.
  signal-expiry-check = prev.writeShellScriptBin "check-signal-expiry" (builtins.readFile ./check-signal-expiry.sh);
}
