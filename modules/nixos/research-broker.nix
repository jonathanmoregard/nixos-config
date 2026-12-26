{ config, pkgs, ... }:
# research-broker: the host-side egress broker for the research agent
# (research-agent docs/egress-broker.md). The research VM holds no third-party
# key: every keyed API call and every scraper call goes through this process,
# which injects the key or scraper bearer and gates model-authored URLs against
# a per-run ledger.
#
#   research VM ──10.0.2.2:8124 (SLIRP = host 127.0.0.1)──▶ research-broker.socket
#   host MCP server (jonathan) ──/run/research-broker/admin.sock──▶ research-broker-admin.socket
#   research-broker.service ──▶ keyed APIs, 127.0.0.1:8123 (scraper microvm hostfwd)
#
# Contract with research-agent's broker/server.py: two inherited sockets named
# by $LISTEN_FDNAMES, `vm` (every route needs a per-run bearer) and `admin`
# (0600 jonathan: only the host MCP and root register runs); keys as files in
# $CREDENTIALS_DIRECTORY under the secret's name, never env, argv or the store;
# code bind-mounted read-only at /run/rb/{broker,scraper}; the scraper bearer
# re-read from /var/lib/scraper-bearer/token per request. A restart fails
# in-flight runs closed (their tokens die with the process).
let
  src = pkgs.research-agent-mcp.src;

  # Stdlib server + curl_cffi for upstream HTTPS (Exa's WAF rejects stdlib
  # TLS fingerprints). Same package the research VM already ships.
  python = pkgs.python3.withPackages (ps: [ ps.curl-cffi ]);

  # exa-api-key stays jonathan-owned for the MCP's host-side fast path;
  # LoadCredential reads every file as root regardless.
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
    # Key rotation: LoadCredential copies each secret once, at start, from
    # /run/agenix/<name>, a path that never changes. The encrypted store file
    # changes on a rekey, so it is the trigger.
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
