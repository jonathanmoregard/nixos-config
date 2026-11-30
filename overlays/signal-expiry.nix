# Signal Desktop ships a hard build expiry: the client refuses to open its
# provisioning/auth websocket once `buildExpiration` passes, failing with
# "build expired, not connecting provisioning socket" and presenting to the
# user as "failed to connect to server". Network is fine; the client is
# simply refusing.
#
# Observed 2026-08-08: nixpkgs was pinned at 2026-05-15, shipping
# signal-desktop 8.8.0, whose 90-day window had closed. Signal was
# unusable on dellan until nixpkgs was bumped (8.21.0).
#
# Unlike Beeper (overlays/beeper.nix), we do NOT repackage Signal here.
# Beeper is an AppImage — version + hash is the whole build. signal-desktop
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
# Consumed by .github/workflows/update-signal.yml.
final: prev:
{
  # Usage:
  #   check-signal-expiry [flake-ref]     measure <flake-ref>'s locked
  #                                       signal-desktop (default: `.`)
  #   check-signal-expiry --asar <path>   measure a specific app.asar
  #
  # The `--asar` form exists because "which Signal build am I actually
  # running?" is a real question independent of the flake: the installed
  # client under /nix/store, or a `nix run` of some other revision, may
  # differ from what the flake currently locks. It is also what
  # tests/signal-expiry.nix drives, so the harness exercises these exact
  # deployed bytes rather than a reimplementation.
  #
  # Emits `key=value` lines on stdout for CI to parse, plus a human line
  # on stderr. Exit 0 whenever the measurement succeeded — including when
  # the build is ALREADY EXPIRED (days_left goes negative). "Expired" is
  # the condition this tool exists to report, not a tool failure. Exit 1
  # only when the expiry genuinely could not be read.
  #
  # writeShellScriptBin (not writeShellApplication), matching
  # overlays/beeper.nix: grep/sed/date/nix come from the caller's PATH
  # rather than the closure, so this stays buildable on a GitHub runner
  # even when the nixpkgs revision has drifted ahead of the binary cache.
  signal-expiry-check = prev.writeShellScriptBin "check-signal-expiry" (builtins.readFile ./check-signal-expiry.sh);
}
