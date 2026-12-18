{ config, pkgs, ... }:
# research-broker: the host-side, credential-injecting egress broker for
# the research agent (research-agent docs/egress-broker.md).
#
# The research VM holds no third-party API key. Every keyed API call (Exa,
# Tavily, eBay, Tradera, EUIPO) and every scraper call goes through this
# host process, which injects the key or the scraper bearer itself and
# gates model-authored URLs against a per-run ledger.
#
#   research VM ──10.0.2.2:8124 (SLIRP = host 127.0.0.1)──▶ research-broker.socket
#   host MCP server (jonathan) ──/run/research-broker/admin.sock──▶ research-broker-admin.socket
#   research-broker.service ──▶ api.exa.ai, api.tavily.com, api.ebay.com, …
#                           ──▶ 127.0.0.1:8123 (scraper microvm hostfwd)
#
# Interface contract with the research-agent repo (broker/server.py):
#   - two inherited sockets, told apart by $LISTEN_FDNAMES: `vm` (TCP
#     127.0.0.1:8124, every route needs a per-run bearer token) and `admin`
#     (unix socket, 0600 jonathan: only the host MCP server and root can
#     register runs);
#   - keys arrive as files in $CREDENTIALS_DIRECTORY, one per agenix secret
#     below, under the secret's own name. Never env, never argv, never the
#     store: PID 1 reads /run/agenix/* as root at start;
#   - code is the pinned research-agent source the MCP wrapper is built
#     from (pkgs.research-agent-mcp.src), bind-mounted read-only at
#     /run/rb/{broker,scraper}. Only those two dirs, never the rest of it;
#   - the scraper bearer is re-read from /var/lib/scraper-bearer/token per
#     request (readable under ProtectSystem=strict).
#
# Lifecycle: the code is an immutable store path, so a pin bump changes
# this unit and the switch restarts it, like every other input. A restart
# fails runs in flight closed (their per-run tokens die with the process);
# the MCP registers the next call afresh. No reload, no state directory.
let
  src = pkgs.research-agent-mcp.src;

  # Stdlib server + curl_cffi for upstream HTTPS (Exa's WAF rejects stdlib
  # TLS fingerprints). Same package the research VM already ships.
  python = pkgs.python3.withPackages (ps: [ ps.curl-cffi ]);

  # The keyed APIs the broker owns. Reused agenix secrets; no new ones.
  # exa-api-key stays jonathan-owned for the MCP's host-side fast path
  # (depth=fast); LoadCredential reads every file as root regardless.
  credentials = [
    "exa-api-key"
    "tavily-api-key"
    "euipo-client-id"
    "euipo-client-secret"
    "ebay-client-id"
    "ebay-client-secret"
    "tradera-app-id"
    "tradera-app-key"
  ];
in
{
  systemd.sockets.research-broker = {
    description = "research-broker VM listener (research VM reaches it as 10.0.2.2:8124)";
    wantedBy = [ "sockets.target" ];
    # Host loopback only. SLIRP turns the research VM's 10.0.2.2:8124 into
    # a connection to host 127.0.0.1:8124; nothing off-host can reach it.
    listenStreams = [ "127.0.0.1:8124" ];
    socketConfig = {
      FileDescriptorName = "vm";
      Service = "research-broker.service";
    };
  };

  systemd.sockets.research-broker-admin = {
    description = "research-broker admin socket (run registration; host MCP server only)";
    wantedBy = [ "sockets.target" ];
    listenStreams = [ "/run/research-broker/admin.sock" ];
    socketConfig = {
      FileDescriptorName = "admin";
      Service = "research-broker.service";
      SocketUser = "jonathan";
      SocketGroup = "root";
      SocketMode = "0600";
      DirectoryMode = "0755";
    };
  };

  systemd.services.research-broker = {
    description = "research-agent egress broker (keyed APIs + scraper proxy, per-run URL ledger)";
    # Inherit both listeners. Without Sockets=, a service only gets the fds
    # of the socket that shares its name.
    requires = [ "research-broker.socket" "research-broker-admin.socket" ];
    after = [ "research-broker.socket" "research-broker-admin.socket" ];
    # A new source restarts the broker on switch. Key rotation: LoadCredential
    # copies the secrets once, at start, from /run/agenix/<name>, a path that
    # never changes; each secret's encrypted store file does change on a
    # rekey, so naming it here restarts the broker with the new keys.
    restartTriggers = [ src ] ++ map (name: "${config.age.secrets.${name}.file}") credentials;
    serviceConfig = {
      Sockets = [ "research-broker.socket" "research-broker-admin.socket" ];
      # -I: isolated (no PYTHON* env, no user site, no script dir on
      # sys.path); the broker sets sys.path to exactly /run/rb.
      # -B: no bytecode written (the code dirs are read-only anyway).
      ExecStart = "${python}/bin/python3 -I -B /run/rb/broker/server.py";
      Restart = "on-failure";
      RestartSec = "2s";

      DynamicUser = true;
      # Reads the scraper bearer (0440 jonathan:scraper-bearer).
      SupplementaryGroups = [ "scraper-bearer" ];
      LoadCredential = map
        (name: "${name}:${config.age.secrets.${name}.path}")
        credentials;

      ProtectHome = "tmpfs";
      BindReadOnlyPaths = [
        "${src}/broker:/run/rb/broker"
        "${src}/scraper:/run/rb/scraper"
      ];

      # Hardening. No PrivateNetwork / IPAddressDeny: the broker needs the
      # internet and 127.0.0.1:8123.
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      PrivateTmp = true;
      PrivateDevices = true;
      PrivateIPC = true;
      PrivateUsers = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      ProtectProc = "invisible";
      ProcSubset = "pid";
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      SystemCallFilter = [ "@system-service" "~@privileged" "~@resources" ];
      SystemCallErrorNumber = "EPERM";
      SystemCallArchitectures = "native";
      CapabilityBoundingSet = "";
      AmbientCapabilities = "";
      KeyringMode = "private";
      DevicePolicy = "closed";
      UMask = "0077";

      # Sized for the per-run ledger cap across both VM slots with headroom.
      MemoryMax = "1G";
      TasksMax = 64;
    };
  };
}
