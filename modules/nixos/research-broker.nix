{ config, lib, pkgs, ... }:
# research-broker: the host-side, credential-injecting egress broker for
# the research agent.
#
# Design: research-agent docs/egress-broker.md §2.2 (process model), §2.4
# (run registration), §5 (this module), §12 (switchover). In one line: once
# the switchover's contract step lands, the research VM holds no
# third-party API key; every keyed API call (Exa, Tavily, eBay, Tradera,
# EUIPO) and every scraper call goes through this host process, which
# injects the key / scraper bearer itself and gates model-authored URLs
# against a per-run ledger. Until then (researchAgent.legacyPaths, the
# expand step) the old direct paths stay open next to it.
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
#   - code is `${src}`, the pinned research-agent source the MCP wrapper is
#     built from (pkgs.research-agent-mcp.src), bind-mounted read-only at
#     /run/rb/{broker,scraper}. Only those two dirs; never the rest of the
#     tree;
#   - the scraper bearer is re-read from /var/lib/scraper-bearer/token per
#     request (readable under ProtectSystem=strict).
#
# Code lifecycle (research-agent docs/egress-broker.md §12.2). The code is
# an immutable store path that changes only with a switch, so the switch
# is the only event, and systemd already has a verb for each case:
#   - presence: the units exist only when src ships broker/server.py
#     (decided at evaluation, `hasBroker`); the switch that first ships it
#     starts the sockets, a switch to a src without it (a pin revert, code⁻¹)
#     stops and removes them. The service stop is a SIGTERM, which the
#     broker always treats as a terminal stop: it serves its registered
#     runs out (≤150 s), then drains;
#   - change: a bump changes RESEARCH_BROKER_CODE_ROOT, so the unit changes
#     and, with reloadIfChanged, the switch RELOADS it (SIGHUP) instead of
#     restarting it. Store-pinned, every SIGHUP is a handover, whatever
#     changed (code, credentials through restartTriggers, the unit): the
#     broker persists the run registry to $STATE_DIRECTORY, stops accepting
#     (new connections queue in the systemd-owned backlog), finishes
#     in-flight requests and exits 0; the next connection starts the new
#     ExecStart with fresh credentials, which loads the registry. Whether
#     realpath(RESEARCH_BROKER_CODE_LINK), which the activation script
#     re-points at the new src, still equals the ROOT the process was
#     started with only labels the log ("code changed" / "code same").
#     ROOT comes from the unit, never from the
#     link at start: a connection that socket-activates the old unit after
#     the link moved would otherwise record the new src as its own.
let
  src = pkgs.research-agent-mcp.src;
  codeLink = "/etc/research-broker/code";

  # A terminal stop (SIGTERM) serves registered runs out (DRAIN_RUNS_BUDGET_S),
  # and keeps accepting requests meanwhile: one taken just before the budget
  # ends is then joined by server_close(), bounded by its route timeout (the
  # longest, a scraper act, after a capability read), behind the read grace
  # for connections still sending. Then two state writes. systemd's SIGKILL
  # must come after all of it, or the run registry handover is lost.
  timeoutStopS = 335;
  stopMarginS = 15;
  stop = pkgs.research-agent-mcp.brokerStop or null;
  secs = x: toString (if builtins.isFloat x && x == builtins.floor x then builtins.floor x else x);

  # Stdlib server + curl_cffi for upstream HTTPS (Exa's WAF rejects stdlib
  # TLS fingerprints). Same package the research VM already ships.
  python = pkgs.python3.withPackages (ps: [ ps.curl-cffi ]);

  # The keyed APIs the broker owns. Reused agenix secrets; no new ones.
  # exa-api-key stays jonathan-owned for the MCP fast path (_direct_exa);
  # LoadCredential reads every file as root regardless of owner.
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
lib.mkIf pkgs.research-agent-mcp.hasBroker {
  assertions = lib.optional (stop != null) {
    assertion = timeoutStopS >= stop.runsBudget + stop.readGrace + stop.healthRead + stop.longestRoute + stopMarginS;
    message = "research-broker: TimeoutStopSec = ${toString timeoutStopS} s is under the broker's terminal stop "
      + "(runs ${secs stop.runsBudget} + read grace ${secs stop.readGrace} + capability read "
      + "${secs stop.healthRead} + longest route ${secs stop.longestRoute} + ${toString stopMarginS} s margin; "
      + "research-agent broker/config.py)";
  };
  # What RESEARCH_BROKER_CODE_LINK names; re-pointed by every switch's
  # activation, before the switch reloads the service.
  environment.etc."research-broker/code".source = src;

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
    # A bump changes ROOT below, so the switch reloads (SIGHUP, handover)
    # rather than restarting (SIGTERM, the terminal stop).
    reloadIfChanged = true;
    # Key rotation. LoadCredential copies the secrets once, at start, from
    # /run/agenix/<name>: a path that never changes, so a rotation alone
    # leaves the unit file as it was and the switch never touches the
    # broker, which keeps serving the old keys. Each secret's encrypted
    # store file (agenix-rekey names it by a hash of the rekeyed
    # ciphertext) does change, so naming it here changes the unit: the
    # switch decrypts the new keys (agenix activation, before units are
    # reloaded), then reloads, and the broker hands over to a successor
    # that socket activation starts with fresh credentials. Every other
    # input (python, ExecStart, environment, hardening, the credential
    # list) is in the unit file itself and reaches the broker the same way.
    # restartTriggers, not reloadTriggers: under reloadIfChanged every
    # change of the unit, X-Restart-Triggers included, is a reload
    # (switch-to-configuration-ng), and nixpkgs warns on reloadTriggers
    # combined with reloadIfChanged for exactly that reason.
    restartTriggers = map (name: "${config.age.secrets.${name}.file}") credentials;
    environment = {
      RESEARCH_BROKER_CODE_LINK = codeLink;
      RESEARCH_BROKER_CODE_ROOT = "${src}";
    };
    serviceConfig = {
      Sockets = [ "research-broker.socket" "research-broker-admin.socket" ];
      # -I: isolated (no PYTHON* env, no user site, no script dir on
      # sys.path); the broker sets sys.path to exactly /run/rb/{broker,scraper}.
      # -B: no bytecode written (the code dirs are read-only anyway).
      ExecStart = "${python}/bin/python3 -I -B /run/rb/broker/server.py";
      # Graceful reload (§12.2): on a code change the broker drains and
      # exits 0, socket activation starts the new code on the next
      # connection. Restart covers crashes only.
      ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
      Restart = "on-failure";
      RestartSec = "2s";
      # Covers the terminal stop: see timeoutStopS (asserted against
      # broker/config.py).
      TimeoutStopSec = timeoutStopS;
      # runs.json, the run registry handed from the old process to the new
      # one across a reload (private to the dynamic user).
      StateDirectory = "research-broker";
      StateDirectoryMode = "0700";

      DynamicUser = true;
      LoadCredential = map
        (name: "${name}:${config.age.secrets.${name}.path}")
        credentials;

      ProtectHome = "tmpfs";
      BindReadOnlyPaths = [
        "${src}/broker:/run/rb/broker"
        "${src}/scraper:/run/rb/scraper"
      ];

      # Hardening (doc §2.2, plus what systemd-analyze still flagged).
      # No PrivateNetwork / IPAddressDeny: the broker needs the internet
      # and 127.0.0.1:8123.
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

      # Sized for the per-run ledger cap (≈40 MB/run) across both VM slots
      # with headroom (§2.5).
      MemoryMax = "1G";
      TasksMax = 64;
    };
  };
}
