set -euo pipefail

if [[ "${1:-}" = "--asar" ]]; then
  if [[ -z "${2:-}" ]]; then
    echo "check-signal-expiry: --asar requires a path" >&2
    exit 1
  fi
  asar="$2"
  version="unknown"
else
  flake_ref="${1:-.}"

  # Signal from the flake's own locked nixpkgs, so this measures what the config
  # would deploy.
  store_path="$(nix build --no-link --print-out-paths \
    "$flake_ref#nixosConfigurations.dellan.pkgs.signal-desktop")"

  version="$(nix eval --raw \
    "$flake_ref#nixosConfigurations.dellan.pkgs.signal-desktop.version")"

  asar="$store_path/share/signal-desktop/app.asar"
fi

if [[ ! -f "$asar" ]]; then
  echo "check-signal-expiry: no app.asar at $asar" >&2
  exit 1
fi

# config/production.json lives inside the asar. Several `buildExpiration`
# values exist (the source default is 0); the real deadline is the largest.
# `|| true`: under pipefail a no-match grep would exit with no message; the
# emptiness check below reports it.
expiry_ms="$(grep --text --only-matching --extended-regexp \
  '"buildExpiration":[0-9]+' "$asar" \
  | grep --only-matching --extended-regexp '[0-9]+' \
  | sort --numeric-sort | tail -1 || true)"

if [[ -z "$expiry_ms" || "$expiry_ms" = "0" ]]; then
  echo "check-signal-expiry: could not read buildExpiration from $asar" >&2
  exit 1
fi

expiry_s=$(( expiry_ms / 1000 ))
now_s="$(date +%s)"

# Floor division: bash truncates toward zero, so a build that expired three
# hours ago would read `0 days left`. Expired is always negative.
secs_left=$(( expiry_s - now_s ))
days_left=$(( secs_left / 86400 ))
if (( secs_left < 0 && secs_left % 86400 != 0 )); then
  days_left=$(( days_left - 1 ))
fi

echo "check-signal-expiry: signal-desktop $version expires $(date -u -d "@$expiry_s" '+%Y-%m-%d %H:%M UTC') — $days_left days left" >&2

echo "version=$version"
echo "expiry_epoch=$expiry_s"
echo "days_left=$days_left"
