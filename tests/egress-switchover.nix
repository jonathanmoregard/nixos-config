# vm-egress-switchover: the egress-broker switchover, end to end
# (research-agent docs/egress-broker.md §12.5, research-agent#41).
#
# Code arrives as in production since #432: research-agent is a pinned store
# path (pkgs.research-agent-mcp.src), and a code step is a SWITCH into a
# configuration built from another pin (§12.5, store-pinned lane spec). The
# host's specialisations are named <era>-<code>: era base (pre-nixos-A) /
# expand / contract, code old (research-agent-old) / new (research-agent-new)
# / new2 (new plus one line outside broker/ and scraper/). Each one is the
# same modules with `nixpkgs.pkgs` extended by the production overlay
# (overlays/source-mcp-servers.nix) fed that pin, so the specialisations
# differ in the src pin only.
#
# Four nodes, no external network:
#   host      plays dellan: the real research-agent-microvm.nix, scraper-microvm.nix,
#             research-broker.nix and research-vm-roll.nix, the real microvm@ units
#             (only their ExecStart/ExecStop replaced), and MCP processes spawned
#             through the specialisation's real research-agent-mcp wrapper, each
#             calling the packaged mcp_server.server _run_agent inside _vm_lock
#             (loadgen.py, via sitecustomize.py).
#   agent     plays the research VM: the guest's own egress module per phase,
#             sshd, user agent, bubblewrap, the real run-agent.sh and shims from
#             the phase's pinned source at /workspace; `claude` is research-agent's
#             tests/e2e/fake_agent.py.
#   scraper   plays the scraper VM: the real scraper/server.py from the phase's
#             pinned source with Playwright + chromium and the real
#             scraper-egress.nix.
#   upstream  plays the internet: dnsmasq + one HTTPS stub (test CA) for Exa,
#             Tavily, eBay, Tradera, IKEA, shop.test, canary.test and
#             a/b.lane.test.
#
# SLIRP is emulated on the test vlan: host owns 10.0.2.2 (nft DNAT of :8123/:8124
# to its loopback, as SLIRP maps the gateway), upstream owns 10.0.2.3 (SLIRP's
# DNS), the hostfwds are socat on host loopback (2223 agent ssh, 2225 scraper ssh,
# 8123 scraper API). The QEMU user NIC (eth0) is removed from every node.
#
# A microVM restart is emulated: microvm@<vm>'s ExecStop/ExecStart (vmctl.py)
# ask the matching node (nodectl.py) to power off (sshd down, agent processes
# killed) or to come up in the specialisation of the phase whose runner
# `current` names (the runner the last roll approved, which a start boots),
# with that runner's pinned source mounted. Every other line of those units
# is microvm.nix's, so T1 tests the real restartTriggers / X-RestartIfChanged.
#
# Shared state between nodes uses virtiofs directories under the driver's
# $SHARED_DIR/lane (one virtiofsd per VM over the same build-host directory):
# the reports dir (host rw, agent /out rw), the scraper bearer, and the two
# control dirs.
#
# The research-agent-new pin carries tests/e2e/fake_agent.py (since
# 1975ae0), so the lane builds from the pins alone. Only a local run
# against an unpushed research-agent tree needs:
#   --override-input research-agent-new path:<research-agent tree>
{ pkgs, inputs }:

let
  lib = pkgs.lib;
  inherit (inputs) microvm researchAgentOld researchAgentNew;

  # research-agent-mcp (wrapper, venv, src, hasBroker) built from a pin by
  # the production overlay itself.
  withPin = pin: pkgs.extend (final: prev: {
    inherit ((import ../overlays/source-mcp-servers.nix {
      inherit (inputs) pyproject-nix uv2nix pyproject-build-systems claude-config-src;
      research-agent-src = pin;
    }) final prev) research-agent-mcp;
  });
  pkgsOld = withPin researchAgentOld;
  pkgsNew = withPin researchAgentNew;
  # code2: the new pin plus one line outside broker/ and scraper/. Its
  # wrapper and venv are new's; only the source the broker and both guests
  # load differs, which is all a bump changes for them.
  pkgsNew2 = pkgsNew.extend (final: prev: {
    research-agent-mcp = prev.research-agent-mcp.override {
      src = prev.runCommand "research-agent-src" { } ''
        cp -r ${prev.research-agent-mcp.src} "$out"
        chmod -R u+w "$out"
        printf '\n<!-- vm-egress-switchover code2 -->\n' >> "$out/README.md"
      '';
    };
  });
  pkgsFor = { old = pkgsOld; new = pkgsNew; new2 = pkgsNew2; };
  srcOf = code: pkgsFor.${code}.research-agent-mcp.src;

  # The (era x code) configurations the timeline visits.
  phases = {
    base = { era = "base"; code = "old"; };
    expand-old = { era = "expand"; code = "old"; };
    expand-new = { era = "expand"; code = "new"; };
    expand-new2 = { era = "expand"; code = "new2"; };
    contract-new = { era = "contract"; code = "new"; };
    # contract-new after a key rotation of ebay-client-secret: its
    # encrypted store file moves (agenix-rekey renames it on every rekey)
    # and its value changes; everything else stays. T4k switches in and
    # back out: the broker reloads with its code unchanged, and the
    # upstream stub sees which secret the successor mints eBay tokens with.
    contract-new-rot = { era = "contract"; code = "new"; rotated = true; };
    contract-old = { era = "contract"; code = "old"; };
  };
  # The agent node's specialisation per era, and the host phase whose guest
  # config it copies (the guest is the same for every code of an era: code
  # reaches the VM as its /workspace share, not in its toplevel).
  eraPhase = { base = "base"; expand = "expand-old"; contract = "contract-new"; };

  # jonathan on the lane host; the agent and scraper guests take theirs from it.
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
  keyEnv = {
    "exa-api-key" = "EXA_API_KEY";
    "tavily-api-key" = "TAVILY_API_KEY";
    "euipo-client-id" = "EUIPO_CLIENT_ID";
    "euipo-client-secret" = "EUIPO_CLIENT_SECRET";
    "ebay-client-id" = "EBAY_CLIENT_ID";
    "ebay-client-secret" = "EBAY_CLIENT_SECRET";
    "tradera-app-id" = "TRADERA_APP_ID";
    "tradera-app-key" = "TRADERA_APP_KEY";
  };
  # Test values. Every one carries LANEKEY-, the marker the jail's own
  # envcheck looks for; the testScript greps for the exact values
  # (LANE.keyValues).
  keyValue = n: "LANEKEY-${n}-5b1d";
  # ebay-client-secret's value in contract-new-rot.
  rotatedEbaySecret = "LANEKEY-ebay-client-secret-rotated-7c2e";

  upstreamNames = [
    "api.exa.ai"
    "mcp.exa.ai"
    "api.tavily.com"
    "api.ebay.com"
    "www.ebay.com"
    "api.tradera.com"
    "www.ikea.com"
    "shop.test"
    "canary.test"
    "api.anthropic.com"
    # T5p: two sites, so the scraper's same-site allowance cannot let the
    # popup and stall navigations through (a ledgered, b never).
    "a.lane.test"
    "b.lane.test"
  ];
  keyedHosts = [ "api.exa.ai" "mcp.exa.ai" "api.tavily.com" "api.ebay.com" "api.tradera.com" ];

  # Addresses. 11.0.0.0/24 is global (the scraper's netguard and egress refuse
  # private and TEST-NET ranges); 10.0.2.0/24 is the emulated SLIRP net.
  # The keyed hosts have an address of their own (#444 CnFgv): the guest's
  # egress is enforced by address (a DNS-fed nft set), and with one address
  # for every name, a name the contract guest may still resolve
  # (api.anthropic.com) would open the keyed hosts' address too.
  ip = {
    upstream = "11.0.0.10";
    keyedUpstream = "11.0.0.11";
    hostSlirp = "10.0.2.2";
    dns = "10.0.2.3";
    agentSlirp = "10.0.2.15";
    agentGlobal = "11.0.0.15";
    scraperSlirp = "10.0.2.16";
    scraperGlobal = "11.0.0.20";
  };

  # Test PKI and ssh keys, world-readable in the store, authenticating nowhere.
  fixtures = pkgs.runCommand "egress-switchover-fixtures"
    { nativeBuildInputs = [ pkgs.openssl pkgs.openssh ]; } ''
      mkdir -p "$out"
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
        -subj /CN=lane-test-ca -keyout "$out/ca.key" -out "$out/ca.pem" \
        -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign
      openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=lane-upstream \
        -keyout "$out/leaf.key" -out leaf.csr
      printf 'subjectAltName=%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\nkeyUsage=digitalSignature\n' \
        "${lib.concatMapStringsSep "," (n: "DNS:${n}") upstreamNames}" > ext
      openssl x509 -req -in leaf.csr -CA "$out/ca.pem" -CAkey "$out/ca.key" -CAcreateserial \
        -days 3650 -extfile ext -out "$out/leaf.pem"
      ssh-keygen -q -t ed25519 -N "" -C lane-research-vm-host -f "$out/agent_host"
      ssh-keygen -q -t ed25519 -N "" -C lane-scraper-vm-host -f "$out/scraper_host"
      ssh-keygen -q -t ed25519 -N "" -C research-agent-host-key -f "$out/client"
    '';

  # The test CA plays a public root, so it goes wherever public roots are:
  # /etc/ssl (security.pki), chromium's NSS DB, and the nixpkgs cacert bundle
  # that python certifi (hence curl_cffi) reads when NIX_SSL_CERT_FILE is
  # unset — bind-mounted over that store file on every node.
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

  # Pre-nixos-A guest egress: nixos-A's module minus exactly its :8124 rule.
  realEgress = ../modules/nixos/research-agent-egress.nix;
  rule8124 = "ip daddr 10.0.2.2 tcp dport 8124 accept\n";
  # The module is applied and its ruleset string edited, not its source
  # rewritten into a builtins.toFile and imported: under `flake check
  # --no-build` Determinate Nix does not materialise that file, and the
  # import fails with "path ... is not valid".
  preAEgress = lib.setFunctionArgs
    (args:
      let
        m = import realEgress args;
        rs = m.config.networking.nftables.ruleset;
      in
      m // {
        _file = "${toString realEgress} (pre-nixos-A, :8124 rule removed)";
        config = lib.recursiveUpdate m.config {
          # Checked inside the value: the ruleset reads config, so an
          # assert at the module's top level would recurse.
          networking.nftables.ruleset =
            assert lib.assertMsg (lib.hasInfix rule8124 rs)
              "vm-egress-switchover: research-agent-egress.nix no longer has the :8124 rule the base phase removes";
            builtins.replaceStrings [ rule8124 ] [ "" ] rs;
        };
      })
    (lib.functionArgs (import realEgress));

  # agenix, replaced: same option shape the modules read, test files behind it.
  ageStub = { lib, ... }: {
    options.age.secrets = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
        options.path = lib.mkOption {
          type = lib.types.str;
          default = "/run/lane-secrets/${name}";
        };
        # The encrypted store file research-broker.nix names in its
        # restartTriggers. The lane never rotates a key: one fixed file per
        # name, the same in every specialisation.
        options.file = lib.mkOption {
          type = lib.types.str;
          default = builtins.toFile "lane-${name}.age" name;
        };
      }));
      default = { };
    };
    config.age.secrets = lib.genAttrs (keyNames ++ [ "research-agent-host-key" ]) (_: { });
  };

  # Pre-nixos-A hosts have no researchAgent.legacyPaths or researchAgent.slots
  # (research-vm-roll.nix defines both); research-agent-microvm.nix (nixos-A's)
  # reads them: true is exactly the pre-A guest, and 2 is the MCP's slot count
  # (overlays/research-agent-mcp.nix's default) its memory check is made with.
  preALegacyOption = { lib, ... }: {
    options.researchAgent.legacyPaths = lib.mkOption { type = lib.types.bool; default = true; };
    options.researchAgent.slots = lib.mkOption { type = lib.types.ints.positive; default = 2; };
  };

  vmctl = pkgs.writeScript "lane-vmctl" ''
    #!${pkgs.python3}/bin/python3
    ${builtins.readFile ./egress-switchover/vmctl.py}
  '';
  nodectl = pkgs.writeScript "lane-nodectl" ''
    #!${pkgs.python3}/bin/python3
    ${builtins.readFile ./egress-switchover/nodectl.py}
  '';

  # The ONLY change to microvm.nix's units: ExecStart and ExecStop of
  # microvm@<vm> (vmctl), plus virtiofsd made inert (nothing to share: the
  # nodes mount the host dirs over virtiofs). Identical in every phase, so a phase
  # switch changes those units exactly when microvm.nix's own lines change.
  laneVmUnits = {
    systemd.services = lib.genAttrs [ "microvm@research-agent" "microvm@scraper" ] (n:
      let vm = lib.removePrefix "microvm@" n; in {
        serviceConfig.ExecStart = lib.mkForce [ "" "+${vmctl} ${vm} start" ];
        serviceConfig.ExecStop = lib.mkForce [ "" "+${vmctl} ${vm} stop" ];
      }) // lib.genAttrs [ "microvm-virtiofsd@research-agent" "microvm-virtiofsd@scraper" ] (_: {
        serviceConfig.ExecStart = lib.mkForce [ "" "${pkgs.coreutils}/bin/sleep infinity" ];
        serviceConfig.Type = lib.mkForce "simple";
      });
  };

  rollTimings = {
    researchAgent.roll.scraperQuietSeconds = 20;
    researchAgent.roll.readyTimeoutSeconds = 120;
  };

  # One host specialisation per phase: the era's modules, and pkgs whose
  # research-agent-mcp is built from the phase's code pin. /etc/lane/mcp
  # names the wrapper a session spawned in this phase runs, as
  # modules/nixos/claude-mcp-servers.nix registers it.
  hostSpec = name: { era, code, rotated ? false }: {
    imports = [
      ../modules/nixos/research-agent-microvm.nix
      ../modules/nixos/scraper-microvm.nix
      laneVmUnits
    ] ++ (if era == "base" then [ preALegacyOption ] else [
      ../modules/nixos/research-broker.nix
      ../modules/nixos/research-vm-roll.nix
      # T7: the real watchdog issues the restart (which boots the approved
      # runner, not the staged one). Its timer stays off: T7 runs the unit by hand, and
      # no other step may meet a watchdog restart.
      ../modules/nixos/research-agent-microvm-healthcheck.nix
      { systemd.timers.research-agent-healthcheck.wantedBy = lib.mkForce [ ]; }
      rollTimings
    ]);
    nixpkgs.pkgs = lib.mkForce pkgsFor.${code};
    # The rotation phase is contract-new to the nodes (vmctl.py/nodectl.py).
    environment.etc."lane/phase".text = if rotated then "contract-new" else name;
    environment.etc."lane/mcp".text = "${pkgsFor.${code}.research-agent-mcp}/bin/research-agent-mcp";
    environment.etc."lane/src".text = "${srcOf code}";
  } // lib.optionalAttrs (era == "base") {
    microvm.vms.research-agent.config = {
      disabledModules = [ realEgress ];
      imports = [ preAEgress ];
    };
  } // lib.optionalAttrs (era != "base") {
    researchAgent.legacyPaths = era == "expand";
  } // lib.optionalAttrs rotated {
    age.secrets.ebay-client-secret.file = lib.mkForce
      (builtins.toFile "lane-ebay-client-secret-rotated.age" "ebay-client-secret rotated");
  } // {
    # Where agenix decrypts: in activation, before the switch reloads any
    # unit (lane-secrets, a boot-time oneshot, only seeds the first boot).
    system.activationScripts.lane-ebay-client-secret = ''
      install -d -m 0755 /run/lane-secrets
      printf %s '${if rotated then rotatedEbaySecret else keyValue "ebay-client-secret"}' > /run/lane-secrets/ebay-client-secret
      chmod 0400 /run/lane-secrets/ebay-client-secret
    '';
  };

  # The lane's half of an MCP process (sitecustomize.py + loadgen.py), on
  # PYTHONPATH of the wrapper's final process.
  laneHook = pkgs.linkFarm "lane-mcp-hook" [
    { name = "sitecustomize.py"; path = ./egress-switchover/sitecustomize.py; }
    { name = "lane_loadgen.py"; path = ./egress-switchover/loadgen.py; }
  ];
  # lane-mcp <name> [keyless]: a session's MCP process, spawned through
  # the wrapper of the specialisation the host is in NOW, as a pane does.
  # It keeps that wrapper (and its code) for life, across later switches.
  # The wrapper's own exports and the bootstrap's /run/agenix reads supply
  # everything; only HOME/USER/PATH and the hook come from here.
  # `keyless`: the stand-in for an MCP spawned while nixos-B's wrapper
  # exports no keys (loadgen.py drops the 8 keyed values).
  laneMcp = pkgs.writeShellScriptBin "lane-mcp" ''
    set -eu
    name=$1
    mcp=$(cat /etc/lane/mcp)
    install -d -m 0755 /run/lane-ctl "/run/lane-ctl/$name.req"
    exec systemd-run --unit="lane-$name" --uid=jonathan --gid=users \
      -p WorkingDirectory=/home/jonathan \
      --setenv=HOME=/home/jonathan --setenv=USER=jonathan \
      --setenv=XDG_RUNTIME_DIR=/run/user/${toString uid} \
      --setenv=PATH=${lib.makeBinPath [ pkgs.openssh pkgs.coreutils pkgs.util-linux ]} \
      --setenv=PYTHONPATH=${laneHook} \
      --setenv=LANE_LOADGEN="$name" \
      --setenv=LANE_KEYLESS="''${2:-}" \
      "$mcp"
  '';

  # What agenix decrypts on dellan for the wrapper (overlays/research-agent-mcp.nix
  # `secretPaths`, plus the host-to-VM key it points RESEARCH_SSH_KEY at),
  # owned by jonathan as there. The 8 keyed values are the test keys; the
  # rest only have to be readable.
  wrapperSecrets = (lib.genAttrs keyNames keyValue) // {
    "anthropic-api-key" = "lane-anthropic";
    "openai-api-key" = "lane-openai";
    "lakera-api-key" = "lane-lakera";
    "claude-token" = "lane-oauth-token";
  };

  # The fake LLM: research-agent's own e2e stand-in, on PATH as `claude`.
  fakeClaude = pkgs.writeShellScriptBin "claude" ''
    exec /run/current-system/sw/bin/python3 ${researchAgentNew}/tests/e2e/fake_agent.py "$@"
  '';

  # virtiofs on a Linux build host (qemu-vm.nix). virtiofsd runs as the
  # sandbox build user, so every node sees the shared files as owned by uid
  # 1000 — jonathan on host, agent and scraper alike, as on dellan.
  # cache=never: each node runs its own virtiofsd over the same directory, so
  # any attribute or page cache lets one node read a file another node has
  # already rewritten as it was before (seen: the host read a 0-byte report
  # the agent had written 131 bytes into).
  share = writable: source: target: { inherit source target writable; cache = "never"; };
  noUserNic = {
    virtualisation.qemu.networkingOptions = lib.mkForce [ ];
    # Not the checkout: the built-in `shared` share would expose all of
    # $SHARED_DIR/lane (bearer included) at /tmp/shared on every node.
    virtualisation.sharedDirectories.shared.source = lib.mkForce ''"$TMPDIR"/xchg'';
    networking.enableIPv6 = false;
  };
  nodectlService = role: {
    systemd.services.lane-nodectl = {
      wantedBy = [ "multi-user.target" ];
      restartIfChanged = false;
      path = [ pkgs.procps pkgs.systemd pkgs.util-linux ];
      serviceConfig.ExecStart = "${nodectl} ${role}";
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "vm-egress-switchover";

  nodes.upstream = { pkgs, ... }: {
    imports = [ noUserNic ];
    virtualisation.memorySize = 768;
    networking.firewall.enable = false;
    networking.interfaces.eth1.ipv4.addresses = lib.mkAfter [
      { address = ip.dns; prefixLength = 24; }
      { address = ip.upstream; prefixLength = 24; }
      { address = ip.keyedUpstream; prefixLength = 24; }
    ];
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
      "f /var/log/canary 0644 root root -"
    ];
    systemd.services.lane-upstream = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart =
        "${pkgs.python3}/bin/python3 ${./egress-switchover/upstream.py} ${fixtures}/leaf.pem ${fixtures}/leaf.key";
    };
  };

  nodes.host = { config, pkgs, ... }: {
    imports = [ microvm.nixosModules.host ageStub noUserNic caBundleModule ];
    virtualisation.memorySize = 3072;
    virtualisation.cores = 2;
    virtualisation.diskSize = 4096;
    # nixpkgs' test-instrumentation turns logrotate off in every test VM
    # (mkOverride 150); T3rot drives the server.log stanza through the real
    # unit, as the hosts run it (enabled by default once a stanza exists).
    services.logrotate.enable = true;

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
      { address = "11.0.0.2"; prefixLength = 24; }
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
      scraper-ssh = { port = 2225; to = "${ip.scraperSlirp}:22"; };
      scraper-api = { port = 8123; to = "${ip.scraperSlirp}:8000"; };
    } // {
      # Test credentials where agenix would decrypt them (/run/lane-secrets
      # for the modules' age.secrets.*.path, /run/agenix for the wrapper's
      # bootstrap, which reads fixed paths); the persisted VM host key where
      # research-agent-microvm.nix's share expects it.
      lane-secrets = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
        script = ''
          install -d -m 0755 /run/lane-secrets
          ${lib.concatMapStringsSep "\n" (n: "printf %s '${keyValue n}' > /run/lane-secrets/${n}") keyNames}
          install -m 0400 ${fixtures}/client /run/lane-secrets/research-agent-host-key
          chmod 0400 /run/lane-secrets/*
          install -d -m 0755 /run/agenix
          ${lib.concatStringsSep "\n" (lib.mapAttrsToList (n: v:
            "printf %s '${v}' > /run/agenix/${n}") wrapperSecrets)}
          install -m 0400 ${fixtures}/client /run/agenix/research-agent-host-key
          chown jonathan:users /run/agenix/*
          chmod 0400 /run/agenix/*
          install -d -m 0700 /var/lib/research-agent/vm-ssh
          install -m 0600 ${fixtures}/agent_host /var/lib/research-agent/vm-ssh/ssh_host_ed25519_key
          install -m 0644 ${fixtures}/agent_host.pub /var/lib/research-agent/vm-ssh/ssh_host_ed25519_key.pub
        '';
      };
    };
    systemd.tmpfiles.rules = [
      "d /home/jonathan/Repos 0755 jonathan users -"
      "d /home/jonathan/Repos/research-agent 0755 jonathan users -"
      "d /home/jonathan/.cache 0755 jonathan users -"
      "d /home/jonathan/.cache/research-agent 0700 jonathan users -"
      "d /run/research-agent 0755 jonathan users -"
      "d /var/lib/research-agent/tool-cache 0777 jonathan users -"
      "d /var/log/switchover 0755 jonathan users -"
      "d /run/lane-ctl 0755 root root -"
    ];
    environment.systemPackages = [
      laneMcp pkgs.jq pkgs.curl pkgs.openssh
    ];
    environment.etc."lane/phase".text = lib.mkDefault "parent";

    specialisation = lib.mapAttrs (n: p: { configuration = hostSpec n p; }) phases;
  };

  nodes.agent = { nodes, pkgs, ... }:
    let
      guestOf = era: nodes.host.specialisation.${eraPhase.${era}}.configuration.microvm.vms.research-agent.config.config;
      g = guestOf "base";
      hasTokenShare = p: lib.any (s: s.tag == "scraper-token") (guestOf p).microvm.shares;
      laneSpec = p: {
        imports = [ (if p == "base" then preAEgress else realEgress) ];
        researchAgent.egress.legacyPaths = (guestOf p).researchAgent.egress.legacyPaths;
        systemd.services.sshd = {
          inherit (g.systemd.services.sshd) requires bindsTo wants;
          after = g.systemd.services.sshd.after;
        };
        virtualisation.fileSystems = lib.mkIf (hasTokenShare p) {
          "/etc/scraper" = {
            device = "bearer";
            fsType = "9p";
            options = [ "trans=virtio" "version=9p2000.L" "ro" ];
          };
        };
      };
    in
    {
      imports = [ noUserNic caBundleModule (nodectlService "agent") ];
      virtualisation.memorySize = 2048;
      virtualisation.cores = 2;
      networking.interfaces.eth1.ipv4.addresses = lib.mkAfter [
        { address = ip.agentSlirp; prefixLength = 24; }
        { address = ip.agentGlobal; prefixLength = 24; }
      ];
      # Every phase's egress module runs on nftables; the parent too, so a
      # phase switch never swaps firewall backends at runtime.
      networking.nftables.enable = true;

      # The research VM's shares, over virtiofs from the same host
      # directories. /workspace is not one: nodectl bind-mounts the store
      # path the booting runner shares (the test VMs see the build store).
      virtualisation.sharedDirectories = {
        out = share true ''"$SHARED_DIR"/lane/reports'' "/out";
        nodectl = share true ''"$SHARED_DIR"/lane/ctl-agent'' "/var/lib/lane-nodectl";
      };
      # The bearer share exists on the "hypervisor" in every phase; a phase
      # mounts it only when its guest config has the scraper-token share.
      virtualisation.qemu.options = [
        ''-virtfs local,path="$SHARED_DIR"/lane/bearer,security_model=none,readonly=on,mount_tag=bearer''
      ];
      systemd.tmpfiles.rules = [ "d /tool-cache 0777 root root -" ];

      users.users.agent = {
        isNormalUser = true;
        inherit (g.users.users.agent) uid;
        shell = pkgs.bashInteractive;
        openssh.authorizedKeys.keys = g.users.users.agent.openssh.authorizedKeys.keys;
      };
      services.openssh = {
        enable = true;
        inherit (g.services.openssh) hostKeys;
        settings = { inherit (g.services.openssh.settings) PasswordAuthentication PermitRootLogin; };
      };
      # The persisted host key the share would carry, and the lane's client
      # key (the guest's own authorized key is research-agent-host-key's).
      systemd.services.lane-agent-keys = {
        wantedBy = [ "multi-user.target" ];
        before = [ "sshd.service" ];
        requiredBy = [ "sshd.service" ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
        script = ''
          install -d -m 0755 /etc/ssh/keys
          install -m 0600 ${fixtures}/agent_host /etc/ssh/keys/ssh_host_ed25519_key
          install -m 0644 ${fixtures}/agent_host.pub /etc/ssh/keys/ssh_host_ed25519_key.pub
          install -d -o agent -g users -m 0700 /home/agent/.ssh
          install -o agent -g users -m 0600 ${fixtures}/client.pub /home/agent/.ssh/authorized_keys
        '';
      };
      # The guest's packages, with the fake agent in the real CLIs' place.
      environment.systemPackages =
        lib.filter (p: !(lib.elem (lib.getName p) [ "claude-code" "codex" ])) g.environment.systemPackages
        ++ [ fakeClaude pkgs.curl pkgs.dig pkgs.procps ];

      specialisation = lib.mapAttrs (era: _: { configuration = laneSpec era; }) eraPhase;
    };

  nodes.scraper = { nodes, pkgs, ... }:
    let
      gs = nodes.host.specialisation.base.configuration.microvm.vms.scraper.config.config;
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
      services.openssh = {
        enable = true;
        inherit (gs.services.openssh) hostKeys;
        settings = { inherit (gs.services.openssh.settings) PasswordAuthentication PermitRootLogin; };
      };
      environment.systemPackages = gs.environment.systemPackages ++ [ pkgs.curl pkgs.nss.tools ];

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
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; User = "scraper"; };
        script = ''
          db=sql:$HOME/.pki/nssdb
          mkdir -p "$HOME/.pki/nssdb"
          ${pkgs.nss.tools}/bin/certutil -d "$db" -L >/dev/null 2>&1 \
            || ${pkgs.nss.tools}/bin/certutil -d "$db" -N --empty-password
          ${pkgs.nss.tools}/bin/certutil -d "$db" -A -n lane-test-ca -t C,, -i ${fixtures}/ca.pem
        '';
      };
      systemd.services.lane-scraper-keys = {
        wantedBy = [ "multi-user.target" ];
        before = [ "sshd.service" ];
        requiredBy = [ "sshd.service" ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
        script = ''
          install -d -m 0755 /etc/ssh/keys
          install -m 0600 ${fixtures}/scraper_host /etc/ssh/keys/ssh_host_ed25519_key
        '';
      };
    };

  testScript = { nodes, ... }: ''
    # The research-agent source of each code pin (pkgs.research-agent-mcp.src).
    LANE_SRCS = ${builtins.toJSON (lib.mapAttrs (code: _: "${srcOf code}") pkgsFor)}
    # Each VM's declared runner per host phase, as {vm: {runner: [phase,
    # ...]}}: vmctl.py boots the node in the phase of the runner `current`
    # names (a start boots what the last roll approved, not the host's).
    LANE_RUNNERS = ${builtins.toJSON (lib.genAttrs [ "research-agent" "scraper" ] (vm:
      lib.mapAttrs (_: lib.unique) (lib.foldl' (acc: p:
        let
          # An attribute name cannot carry store context; the runners are
          # in the host's closure regardless.
          r = builtins.unsafeDiscardStringContext
            "${nodes.host.specialisation.${p}.configuration.microvm.vms.${vm}.config.config.microvm.declaredRunner}";
          ph = if phases.${p}.rotated or false then "contract-new" else p;
        in acc // { ${r} = (acc.${r} or [ ]) ++ [ ph ]; }) { } (builtins.attrNames phases))))}
    LANE = ${builtins.toJSON {
      # The 8 exact values: T5/T5b grep for these, never for the bare
      # LANEKEY- prefix, which fake_agent.py itself carries as KEY_MARK
      # and so sits in the checkout the agent mounts as /workspace (b10).
      keyValues = map keyValue keyNames;
      inherit keyedHosts;
      inherit (ip) agentGlobal keyedUpstream;
    }}
    # T4k: the eBay keyset before and after the rotation (its own name: one
    # value type, for the driver's type check).
    LANE_EBAY = ${builtins.toJSON {
      id = keyValue "ebay-client-id";
      secret = keyValue "ebay-client-secret";
      rotatedSecret = rotatedEbaySecret;
    }}
  '' + builtins.readFile ./egress-switchover/script.py;
}
