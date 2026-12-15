# vm-research-egress: the research-agent egress broker, final state, end to end
# (research-agent docs/egress-broker.md).
#
# Four nodes, no external network:
#   host      plays the workstation: the real research-agent-microvm.nix,
#             scraper-microvm.nix and research-broker.nix, the real microvm@
#             units (only their ExecStart/ExecStop replaced), and research
#             calls made through the real research-agent-mcp wrapper, each
#             calling the packaged mcp_server.server _run_agent inside
#             _vm_lock (lane_call.py, via sitecustomize.py).
#   agent     plays the research VM: the guest's own egress module, sshd,
#             user agent, the guest's packages, the real run-agent.sh and
#             shims from the pinned source at /workspace; `claude` is
#             fake_agent.py, which drives those shims as the CLI would.
#   scraper   plays the scraper VM: the real scraper/server.py from the pinned
#             source with Playwright + chromium and the real scraper-egress.nix.
#   upstream  plays the internet: dnsmasq + one HTTPS stub (test CA).
#
# SLIRP is emulated on the test vlan: host owns 10.0.2.2 (nft DNAT of
# :8123/:8124 to its loopback, as SLIRP maps the gateway), upstream owns
# 10.0.2.3 (SLIRP's DNS), the hostfwds are socat on host loopback (2223 agent
# ssh, 8123 scraper API). The QEMU user NIC (eth0) is removed from every node.
#
# Nothing here boots a real microVM (no nested KVM in CI); after the deploy a
# real research(depth=normal) on the host is the real-boot proof.
{ pkgs, inputs }:

let
  lib = pkgs.lib;
  inherit (inputs) microvm;
  mcp = pkgs.research-agent-mcp;

  # jonathan on the lane host; the guests take their uids from it.
  uid = 1000;

  keyNames = [
    "exa-api-key"
    "tavily-api-key"
    "euipo-client-id"
    "euipo-client-secret"
    "ebay-client-id"
    "ebay-client-secret"
    "tradera-app-id"
    "tradera-app-key"
  ];
  # Test values. The testScript greps for these exact values, never for the
  # bare LANEKEY- prefix, which fake_agent.py itself carries (KEY_MARK).
  keyValue = n: "LANEKEY-${n}-5b1d";
  # What agenix decrypts on the workstation, by owner: the wrapper's own
  # inputs (jonathan) and the seven keys only research-broker reads (root).
  # exa-api-key stays jonathan's for the MCP's host-side fast path.
  agenix = (lib.genAttrs keyNames (n: { value = keyValue n; owner = "root"; })) // {
    "exa-api-key" = { value = keyValue "exa-api-key"; owner = "jonathan"; };
    "anthropic-api-key" = { value = "lane-anthropic"; owner = "jonathan"; };
    "openai-api-key" = { value = "lane-openai"; owner = "jonathan"; };
    "lakera-api-key" = { value = "lane-lakera"; owner = "jonathan"; };
    "claude-token" = { value = "lane-oauth-token"; owner = "jonathan"; };
  };

  keyedHosts = [ "api.exa.ai" "mcp.exa.ai" "api.tavily.com" "api.ebay.com" "api.tradera.com" ];
  upstreamNames = keyedHosts ++ [ "shop.test" "canary.test" "api.anthropic.com" ];

  # 11.0.0.0/24 is global (the scraper's netguard and egress refuse private
  # and TEST-NET ranges); 10.0.2.0/24 is the emulated SLIRP net. The keyed
  # hosts have an address of their own: the guest's egress is enforced by
  # address, and with one address for every name, api.anthropic.com (which
  # the guest may resolve) would open the keyed hosts' address too.
  ip = {
    upstream = "11.0.0.10";
    keyedUpstream = "11.0.0.11";
    hostGlobal = "11.0.0.2";
    hostSlirp = "10.0.2.2";
    dns = "10.0.2.3";
    agentSlirp = "10.0.2.15";
    agentGlobal = "11.0.0.15";
    scraperSlirp = "10.0.2.16";
    scraperGlobal = "11.0.0.20";
  };

  fixtures = pkgs.runCommand "research-egress-fixtures"
    { nativeBuildInputs = [ pkgs.openssl pkgs.openssh ]; }
    "bash ${./research-egress/fixtures.sh} $out ${lib.escapeShellArgs upstreamNames}";

  # The test CA plays a public root, so it goes wherever public roots are:
  # /etc/ssl (security.pki), chromium's NSS DB, and the nixpkgs cacert bundle
  # that python certifi (hence curl_cffi) reads when NIX_SSL_CERT_FILE is
  # unset, bind-mounted over that store file on every node.
  caBundle = pkgs.runCommand "lane-ca-bundle.crt" { } ''
    cat ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt ${fixtures}/ca.pem > "$out"
  '';
  caBundleModule = {
    security.pki.certificateFiles = [ "${fixtures}/ca.pem" ];
    systemd.services.lane-ca-bundle = {
      wantedBy = [ "multi-user.target" ];
      before = [ "multi-user.target" "network.target" ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = "${pkgs.util-linux}/bin/mount --bind ${caBundle} ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    };
  };

  # agenix, replaced: the option shape research-broker.nix reads, with the
  # files at the paths agenix decrypts to (the testScript writes them).
  ageStub = { lib, ... }: {
    options.age.secrets = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
        options.path = lib.mkOption { type = lib.types.str; default = "/run/agenix/${name}"; };
        options.file = lib.mkOption { type = lib.types.str; default = builtins.toFile "lane-${name}.age" name; };
      }));
      default = { };
    };
    config.age.secrets = lib.genAttrs keyNames (_: { });
  };

  python = "${pkgs.python3}/bin/python3";

  # The ONLY change to microvm.nix's units: ExecStart and ExecStop of
  # microvm@<vm> (vmctl.py), virtiofsd made inert (the nodes mount the host
  # dirs over virtiofs), and no autostart: the testScript starts both VMs once
  # their nodes are up.
  laneVmUnits = {
    systemd.services = lib.genAttrs [ "microvm@research-agent" "microvm@scraper" ] (n:
      let vm = lib.removePrefix "microvm@" n; in {
        wantedBy = lib.mkForce [ ];
        serviceConfig.ExecStart = lib.mkForce [ "" "+${python} ${./research-egress/vmctl.py} ${vm} start" ];
        serviceConfig.ExecStop = lib.mkForce [ "" "+${python} ${./research-egress/vmctl.py} ${vm} stop" ];
      }) // lib.genAttrs [ "microvm-virtiofsd@research-agent" "microvm-virtiofsd@scraper" ] (_: {
        serviceConfig.ExecStart = lib.mkForce [ "" "${pkgs.coreutils}/bin/sleep infinity" ];
        serviceConfig.Type = lib.mkForce "simple";
      });
  };

  # The lane's half of an MCP process, on PYTHONPATH of the wrapper's
  # final process.
  laneHook = pkgs.linkFarm "lane-mcp-hook" [
    { name = "sitecustomize.py"; path = ./research-egress/sitecustomize.py; }
    { name = "lane_call.py"; path = ./research-egress/lane_call.py; }
  ];

  # The fake LLM, on PATH as `claude`: drives the real shims (fake_agent.py).
  fakeClaude = pkgs.writeShellScriptBin "claude" ''
    exec /run/current-system/sw/bin/python3 ${./research-egress/fake_agent.py} "$@"
  '';

  # virtiofs on a Linux build host. virtiofsd runs as the sandbox build user,
  # so every node sees the shared files as owned by uid 1000, jonathan on
  # host, agent and scraper alike. cache=never: each node runs its own
  # virtiofsd over the same directory, so a cache would let one node read a
  # file another has rewritten as it was before.
  share = writable: source: target: { inherit source target writable; cache = "never"; };
  noUserNic = {
    virtualisation.qemu.networkingOptions = lib.mkForce [ ];
    # Not the lane dir: the built-in `shared` share would expose all of
    # $SHARED_DIR/lane (bearer included) at /tmp/shared on every node.
    virtualisation.sharedDirectories.shared.source = lib.mkForce ''"$TMPDIR"/xchg'';
    networking.enableIPv6 = false;
  };
  nodectlService = role: {
    systemd.services.lane-nodectl = {
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.procps pkgs.systemd pkgs.util-linux ];
      serviceConfig.ExecStart = "${python} ${./research-egress/nodectl.py} ${role}";
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "vm-research-egress";

  nodes.upstream = { pkgs, ... }: {
    imports = [ noUserNic ];
    virtualisation.memorySize = 768;
    networking.firewall.enable = false;
    networking.interfaces.eth1.ipv4.addresses = lib.mkAfter [
      { address = ip.dns; prefixLength = 24; }
      { address = ip.upstream; prefixLength = 24; }
      { address = ip.keyedUpstream; prefixLength = 24; }
    ];
    environment.systemPackages = [ pkgs.dig pkgs.curl ];
    services.dnsmasq = {
      enable = true;
      resolveLocalQueries = false;
      settings = {
        no-resolv = true;
        no-hosts = true;
        address = map (n: "/${n}/${if lib.elem n keyedHosts then ip.keyedUpstream else ip.upstream}") upstreamNames;
        log-queries = true;
      };
    };
    systemd.tmpfiles.rules = [
      "d /var/log/upstream 0755 root root -"
      "f /var/log/upstream/requests.jsonl 0644 root root -"
      "f /var/log/canary 0644 root root -"
    ];
    systemd.services.lane-upstream = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${python} ${./research-egress/upstream.py} ${fixtures}/leaf.pem ${fixtures}/leaf.key";
    };
  };

  nodes.host = { pkgs, ... }: {
    imports = [
      microvm.nixosModules.host
      ageStub
      noUserNic
      caBundleModule
      laneVmUnits
      ../modules/nixos/research-agent-microvm.nix
      ../modules/nixos/scraper-microvm.nix
      ../modules/nixos/research-broker.nix
    ];
    virtualisation.memorySize = 3072;
    virtualisation.cores = 2;
    virtualisation.diskSize = 4096;

    users.users.jonathan = {
      isNormalUser = true;
      inherit uid;
      linger = true;
    };

    virtualisation.sharedDirectories = {
      reports = share true ''"$SHARED_DIR"/lane/reports'' "/home/jonathan/Repos/research-agent/reports";
      bearer = share true ''"$SHARED_DIR"/lane/bearer'' "/var/lib/scraper-bearer";
      ctlagent = share true ''"$SHARED_DIR"/lane/ctl-agent'' "/var/lib/lane-vmctl/research-agent";
      ctlscraper = share true ''"$SHARED_DIR"/lane/ctl-scraper'' "/var/lib/lane-vmctl/scraper";
    };

    # SLIRP, emulated: 10.0.2.2 is this host's loopback for :8123/:8124.
    networking.firewall.enable = false;
    networking.nameservers = [ ip.dns ];
    networking.interfaces.eth1.ipv4.addresses = lib.mkAfter [
      { address = ip.hostSlirp; prefixLength = 24; }
      { address = ip.hostGlobal; prefixLength = 24; }
    ];
    boot.kernel.sysctl."net.ipv4.conf.all.route_localnet" = 1;
    boot.kernel.sysctl."net.ipv4.conf.eth1.route_localnet" = 1;
    networking.nftables.enable = true;
    networking.nftables.tables.lane-slirp = {
      family = "ip";
      content = ''
        chain prerouting {
          type nat hook prerouting priority dstnat; policy accept;
          ip daddr ${ip.hostSlirp} tcp dport { 8123, 8124 } dnat to 127.0.0.1
        }
      '';
    };
    systemd.services = lib.mapAttrs' (name: v: lib.nameValuePair "lane-hostfwd-${name}" {
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      serviceConfig.ExecStart =
        "${pkgs.socat}/bin/socat TCP-LISTEN:${toString v.port},bind=127.0.0.1,reuseaddr,fork TCP:${v.to}";
      serviceConfig.Restart = "always";
    }) {
      agent-ssh = { port = 2223; to = "${ip.agentSlirp}:22"; };
      scraper-api = { port = 8123; to = "${ip.scraperSlirp}:8000"; };
    };
    systemd.tmpfiles.rules = [
      "d /home/jonathan/Repos 0755 jonathan users -"
      "d /home/jonathan/Repos/research-agent 0755 jonathan users -"
      "d /home/jonathan/.cache 0755 jonathan users -"
      "d /home/jonathan/.cache/research-agent 0700 jonathan users -"
      "d /run/research-agent 0755 jonathan users -"
      "d /var/log/lane 0755 jonathan users -"
    ];
    environment.systemPackages = [ pkgs.jq pkgs.curl pkgs.openssh ];
  };

  nodes.agent = { nodes, pkgs, ... }:
    let
      g = nodes.host.microvm.vms.research-agent.config.config;
    in
    {
      imports = [ noUserNic caBundleModule (nodectlService "agent") ../modules/nixos/research-agent-egress.nix ];
      virtualisation.memorySize = 2048;
      virtualisation.cores = 2;
      networking.interfaces.eth1.ipv4.addresses = lib.mkAfter [
        { address = ip.agentSlirp; prefixLength = 24; }
        { address = ip.agentGlobal; prefixLength = 24; }
      ];

      # The research VM's shares, over virtiofs from the same host
      # directories. /workspace is not one: nodectl bind-mounts the store
      # path the runner shares (the test VMs see the build store).
      virtualisation.sharedDirectories = {
        out = share true ''"$SHARED_DIR"/lane/reports'' "/out";
        nodectl = share true ''"$SHARED_DIR"/lane/ctl-agent'' "/var/lib/lane-nodectl";
      };
      systemd.tmpfiles.rules = [ "d /tool-cache 0777 root root -" ];

      users.users.agent = {
        isNormalUser = true;
        inherit (g.users.users.agent) uid;
        shell = pkgs.bashInteractive;
      };
      # The lane's client key in place of research-agent-host-key's (as a
      # file: authorizedKeys.keyFiles would read it at evaluation).
      environment.etc."ssh/authorized_keys.d/agent" = { source = "${fixtures}/client.pub"; mode = "0444"; };
      services.openssh = {
        enable = true;
        inherit (g.services.openssh) hostKeys;
        settings = { inherit (g.services.openssh.settings) PasswordAuthentication PermitRootLogin; };
      };
      # The persisted host key the ssh-keys share would carry.
      environment.etc."ssh/keys/ssh_host_ed25519_key" = { source = "${fixtures}/agent_host"; mode = "0600"; };
      systemd.services.sshd = { inherit (g.systemd.services.sshd) after requires bindsTo wants; };
      # The guest's packages, with the fake agent in the real CLIs' place.
      environment.systemPackages =
        lib.filter (p: !(lib.elem (lib.getName p) [ "claude-code" "codex" ])) g.environment.systemPackages
        ++ [ fakeClaude pkgs.curl pkgs.dig pkgs.procps ];
    };

  nodes.scraper = { nodes, pkgs, ... }:
    let
      gs = nodes.host.microvm.vms.scraper.config.config;
      unit = gs.systemd.services.scraper-http;
    in
    {
      imports = [ noUserNic caBundleModule (nodectlService "scraper") ../modules/nixos/scraper-egress.nix ];
      virtualisation.memorySize = 3072;
      virtualisation.cores = 2;
      networking.nameservers = [ ip.dns ];
      networking.interfaces.eth1.ipv4.addresses = lib.mkAfter [
        { address = ip.scraperSlirp; prefixLength = 24; }
        { address = ip.scraperGlobal; prefixLength = 24; }
      ];
      networking.firewall.allowedTCPPorts = gs.networking.firewall.allowedTCPPorts;

      virtualisation.sharedDirectories = {
        bearer = share false ''"$SHARED_DIR"/lane/bearer'' "/etc/scraper";
        nodectl = share true ''"$SHARED_DIR"/lane/ctl-scraper'' "/var/lib/lane-nodectl";
      };

      users.users.scraper = {
        isNormalUser = true;
        inherit (gs.users.users.scraper) uid;
      };
      environment.systemPackages = gs.environment.systemPackages;

      # The scraper guest's own unit (fields named, not copied wholesale);
      # started by nodectl when the host starts microvm@scraper.
      systemd.services.scraper-http = {
        inherit (unit) description;
        after = [ "network-online.target" "lane-scraper-trust.service" ];
        wants = [ "network-online.target" ];
        requires = [ "lane-scraper-trust.service" ];
        environment = {
          inherit (unit.environment)
            PLAYWRIGHT_BROWSERS_PATH PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS SCRAPER_TOKEN_FILE SCRAPER_PORT;
        };
        serviceConfig = { inherit (unit.serviceConfig) User ExecStart Restart RestartSec MemoryMax; };
      };
      systemd.services.lane-scraper-trust = {
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "scraper";
          ExecStart = "${pkgs.bash}/bin/bash ${./research-egress/scraper-trust.sh} ${pkgs.nss.tools}/bin/certutil ${fixtures}/ca.pem";
        };
      };
    };

  # One prelude constant per value type, for the driver's type check.
  testScript = ''
    LANE_AGENIX = ${builtins.toJSON agenix}
    LANE_KEYS = ${builtins.toJSON (map keyValue keyNames)}
    LANE_KEYED = ${builtins.toJSON keyedHosts}
    LANE = ${builtins.toJSON {
      inherit (ip) agentGlobal keyedUpstream hostGlobal scraperGlobal;
      hostKey = "${fixtures}/client";
      mcp = "${mcp}/bin/research-agent-mcp";
      hook = "${laneHook}";
      path = lib.makeBinPath [ pkgs.openssh pkgs.coreutils pkgs.util-linux ];
    }}
  '' + builtins.readFile ./research-egress/script.py;
}
