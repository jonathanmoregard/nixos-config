{ config, lib, ... }:
# research-agent guest egress: an IP allowlist that DNS fills in. Imported by
# the guest in research-agent-microvm.nix and by tests/microvm.nix's `agent`
# node, which runs it against a fake upstream.
#
#   agent ─getaddrinfo─▶ resolved stub (127.0.0.53) ─▶ dnsmasq (127.0.0.1:53)
#     ─▶ upstream (SLIRP resolver 10.0.2.3)
#
# dnsmasq's nftset= adds the IPv4 addresses of an allowlisted name's answer to
# research_allowed before returning it, so an address is allowed the moment the
# agent learns it; CDN TTLs of seconds defeat any resolve-and-refresh scheme.
# The set is chosen by the question name and gets every A record, CNAME targets
# included, so only the asked name is listed. Matching is suffix-wise: a name
# also covers its subdomains.
#
# The uplink must not give resolved a per-link DNS server (UseDNS=false in
# research-agent-microvm.nix): its answers would never fill the set, so their
# addresses would stay blocked. resolved stays because the agent jail
# (research-agent scripts/run-agent.sh) bind-mounts /run/systemd/resolve. IPv4
# only: the guest has IPv6 disabled.
let
  cfg = config.researchAgent.egress;

  # Rendered into dnsmasq's per-domain `server=` forwards and its nftset.
  egressAllowlist = [
    "api.anthropic.com"
    # Codex: ChatGPT sessions call chatgpt.com and refresh OAuth tokens through
    # auth.openai.com; OPENAI_API_KEY auth uses api.openai.com.
    "chatgpt.com"
    "auth.openai.com"
    "api.openai.com"
    # Keyless bulk open-data sources. Neither takes a model-authored URL nor
    # holds a key, so they stay direct instead of going through the broker.
    # Bolagsverket open-data bulk file:
    "vardefulla-datamangder.bolagsverket.se"
    # PRV open-data FTP (Swedish trademark register), used by prv_shim.
    "opendata.prv.se"
    # Keyed APIs (Exa, Tavily, EUIPO, eBay, Tradera) stay out: the guest holds
    # none of their keys and reaches them through the host's research-broker.
  ];
in
{
  options.researchAgent.egress.upstreamDns = lib.mkOption {
    type = lib.types.str;
    # qemu user-mode (SLIRP) networking's built-in resolver.
    default = "10.0.2.3";
    description = ''
      The DNS server dnsmasq forwards to. Every answer from it for an
      allowlisted name opens egress to the returned addresses.
    '';
  };

  config = {
    networking.nftables = {
      enable = true;
      ruleset = ''
        table inet filter {
          # Filled at resolution time by dnsmasq (nftset= below).
          set research_allowed {
            type ipv4_addr
            flags interval
          }

          chain input {
            type filter hook input priority 0; policy drop;
            iif lo accept
            ct state established,related accept
            tcp dport 22 accept
          }

          chain output {
            type filter hook output priority 0; policy drop;
            oif lo accept
            ct state established,related accept
            # DNS only to the one upstream, and only from dnsmasq
            # (everything local reaches dnsmasq over lo). A bare
            # `dport 53 accept` would be a raw TCP/UDP pipe to any
            # address on :53, around the allowlist entirely; without
            # skuid, any guest process could query the upstream directly
            # and skip dnsmasq's name allowlist (see header).
            ip daddr ${cfg.upstreamDns} udp dport 53 meta skuid "dnsmasq" accept
            ip daddr ${cfg.upstreamDns} tcp dport 53 meta skuid "dnsmasq" accept
            ip daddr @research_allowed tcp dport 443 accept
            # research-broker (modules/nixos/research-broker.nix).
            # 10.0.2.2 is the SLIRP host gateway from inside this VM
            # (qemu user-mode default) and maps to host loopback, where
            # research-broker.socket listens on 127.0.0.1:8124. This is
            # the guest's only path to the keyed APIs and to the scraper:
            # the scraper's host port (8123) is deliberately not opened,
            # so every render goes through the broker's URL gate.
            ip daddr 10.0.2.2 tcp dport 8124 accept
          }
        }
      '';
      # The build-time ruleset check runs in a sandbox with no dnsmasq
      # user; check the same ruleset against one that exists there.
      preCheckRuleset = ''
        sed -i 's/skuid "dnsmasq"/skuid "root"/g' ruleset.conf
      '';
    };

    # No cache anywhere on the path: dnsmasq fills the set only on an upstream
    # reply, so a set emptied by an nftables reload would stay empty for cached
    # names.
    networking.nameservers = [ "127.0.0.1" ];
    services.resolved = {
      enable = true;
      settings.Resolve = {
        Cache = "no";
        # An empty FallbackDNS disables systemd's compiled-in public resolvers,
        # which resolved would otherwise query directly, around dnsmasq,
        # whenever it thinks it has no DNS server.
        FallbackDNS = "";
      };
    };

    services.dnsmasq = {
      enable = true;
      # resolv.conf and resolved are wired here; this option would route
      # dnsmasq's upstreams through resolvconf instead of `server`.
      resolveLocalQueries = false;
      settings = {
        listen-address = "127.0.0.1";
        bind-interfaces = true;
        no-resolv = true;
        no-poll = true;
        # Forward only allowlisted domains; every other name gets NXDOMAIN
        # locally, so data in query labels cannot reach an attacker's
        # nameserver. Subdomain labels still reach the listed domain's own
        # nameservers. The longest matching domain wins, so each `server=` beats
        # `/#/`.
        server = map (domain: "/${domain}/${cfg.upstreamDns}") egressAllowlist;
        address = [ "/#/" ];
        cache-size = 0;
        nftset = [
          "/${lib.concatStringsSep "/" egressAllowlist}/4#inet#filter#research_allowed"
        ];
        # One journal line per inserted address: the audit trail of opened
        # egress.
        log-queries = true;
      };
    };

    # The set must exist before the first answer, or the insert fails and the
    # agent gets an address it cannot reach. Requires= also stops dnsmasq with
    # nftables, so nothing answers while the ruleset is absent.
    systemd.services.dnsmasq = {
      after = [ "nftables.service" ];
      requires = [ "nftables.service" ];
    };
  };
}
