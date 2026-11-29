# Import with: import ./wait-for-github.nix { inherit pkgs; }
# Tested by tests/wait-for-github.nix.
{ pkgs }:
# wait-for-github <api-url> [budget-seconds]: bounded wait until the host
# the broker calls (services.githubAppBroker.apiUrl: api.github.com on the
# laptop, the fake API in vm-base) accepts a TCP connection (DNS + route).
# The 20-min calendar timer fires
# in the same second the user manager thaws after suspend, before Wi-Fi
# reassociates — observed 2026-11-28 at 12:29:40 and 14:00:03: every mint
# failed, the host token aged past its 55-min limit, and the Codex sync and
# aggregator ingest failed behind it. Same probe as aggregator-ingest's
# (modules/nixos/aggregator-ingest-timer.nix). Always exits 0: when the
# budget runs out the mint runs anyway and reports the real failure.
pkgs.writeShellApplication {
  name = "wait-for-github";
  runtimeInputs = [ pkgs.coreutils pkgs.bash ];
  text = ''
    url="$1"
    budget="''${2:-90}"
    # scheme://host[:port][/path] → host, port (scheme default).
    rest="''${url#*://}"
    authority="''${rest%%/*}"
    host="''${authority%%:*}"
    port="''${authority##*:}"
    if [ "$port" = "$authority" ]; then
      case "$url" in
        http://*) port=80 ;;
        *) port=443 ;;
      esac
    fi
    if ! [[ "$host" =~ ^[A-Za-z0-9.-]+$ && "$port" =~ ^[0-9]+$ ]]; then
      echo "wait-for-github: cannot parse host:port from '$url'; not waiting" >&2
      exit 0
    fi
    start=$SECONDS
    # Single quotes on purpose: host and port reach the inner bash as $1/$2,
    # never spliced into its source.
    # shellcheck disable=SC2016
    until timeout 5 bash -c ': </dev/tcp/$1/$2' _ "$host" "$port" 2>/dev/null; do
      if [ $((SECONDS - start)) -ge "$budget" ]; then
        echo "wait-for-github: $host:$port unreachable after $((SECONDS - start))s; minting anyway" >&2
        exit 0
      fi
      sleep 2
    done
    if [ $((SECONDS - start)) -gt 0 ]; then
      echo "wait-for-github: network reachable after $((SECONDS - start))s" >&2
    fi
  '';
}
