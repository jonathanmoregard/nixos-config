# network-online: can this host reach github.com:443 right now (DNS plus a TCP
# connect, 5 s timeout)? The failure recorder (lib/unit-failure.nix,
# quietOffline) writes its record first, then asks this and suppresses the
# toast when offline: every background sync talks to GitHub, and offline toasts
# would teach the operator to ignore the real ones. A GitHub outage reads as
# offline too. NETWORK_ONLINE_PROBE (host:port) overrides the target for tests.
{ pkgs }:
pkgs.writeShellApplication {
  name = "network-online";
  runtimeInputs = [ pkgs.bash pkgs.coreutils ];
  text = builtins.readFile ./network-online.sh;
}
