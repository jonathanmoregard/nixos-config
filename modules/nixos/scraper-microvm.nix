{ config, lib, pkgs, ... }:
# scraper microVM: the JS-rendering crawler beside research-agent. Chromium runs
# attacker-controlled JS on every render, so it lives in a VM that holds nothing
# worth taking (no API keys, no operator data, nothing kept across calls), and
# the research-agent allowlist stays narrow.
#
# The host's scraper-bearer-init writes a per-boot token, read per request by
# research-broker and shared read-only into this VM at /etc/scraper/token; the
# research-agent VM does not have it. The API (guest :8000, host 127.0.0.1:8123)
# has one caller, research-broker, which gates each URL against the run's
# ledger. Outbound is public only (scraper-egress.nix).
let
  # Captured here: inside the guest module below, `config` is the guest's.
  hostJonathanUid = config.users.users.jonathan.uid;
  researchAgentSrc = pkgs.research-agent-mcp.src;
in
{
  # Per-boot random bearer. Both consumers read it on demand, so rotating is
  # restarting scraper-bearer-init, then scraper-http. The directory is
  # traverse-only, so the file mode set in scraper-bearer-init.sh decides who
  # reads it.
  users.groups.scraper-bearer = { };
  systemd.tmpfiles.rules = [
    "d /var/lib/scraper-bearer 0711 root root -"
    "d /var/lib/scraper 0700 root root -"
    "d /var/lib/scraper/vm-ssh 0700 root root -"
  ];

  systemd.services.scraper-bearer-init = {
    description = "Generate per-boot bearer token for the scraper microvm HTTP API";
    wantedBy = [ "multi-user.target" ];
    # The token must exist before scraper-http reads it at startup and before
    # research-broker forwards the first call.
    before = [
      "microvm@scraper.service"
      "microvm@research-agent.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    path = [ pkgs.coreutils ];
    environment.BEARER_OWNER = config.users.users.jonathan.name;
    script = builtins.readFile ./scraper-bearer-init.sh;
  };

  systemd.services."microvm@scraper".restartTriggers = [ researchAgentSrc ];

  imports = [ ./microvm-store-disk.nix ];

  microvm.vms.scraper = {
    config = { config, pkgs, ... }: {
      imports = [ ./scraper-egress.nix ];

      microvm = {
        hypervisor = "qemu";
        # Built at VM start by microvm-store-disk.nix, so no closure carries it.
        storeDisk = lib.mkForce "/var/lib/microvm-store-disks/scraper.erofs";
        vcpu = 2;
        # Chromium with one page open holds ~600-900 MB; 3 GiB leaves room for
        # the OS, virtiofs and a second concurrent render.
        mem = 3072;

        shares = [
          {
            # The research-agent source, where scraper/server.py lives.
            # Read-only so a chromium sandbox escape cannot rewrite it on the
            # host; microvm.nix shares default to readOnly = false. Context
            # dropped and restart wired as in research-agent-microvm.nix.
            source = builtins.unsafeDiscardStringContext "${researchAgentSrc}";
            mountPoint = "/workspace";
            tag = "workspace";
            proto = "virtiofs";
            readOnly = true;
          }
          {
            # Read-only so a chromium escape cannot replace the token; the host
            # rotates it. scraper-http re-reads it on every request.
            source = "/var/lib/scraper-bearer";
            mountPoint = "/etc/scraper";
            tag = "scraper-token";
            proto = "virtiofs";
            readOnly = true;
          }
          {
            # Persisted SSH host keys, so the known_hosts pin survives reboots.
            # RW because sshd writes first-boot keys back here; an escape that
            # rotated them shows up as a changed host identification on the next
            # operator ssh.
            source = "/var/lib/scraper/vm-ssh";
            mountPoint = "/etc/ssh/keys";
            tag = "ssh-keys";
            proto = "virtiofs";
          }
        ];

        interfaces = [
          {
            type = "user";
            id = "qemu0";
            # Distinct from research-agent's MAC, in case anything ever bridges
            # instead of using SLIRP.
            mac = "02:00:00:00:00:02";
          }
        ];

        forwardPorts = [
          # ssh, for interactive debug only; the scraper is reached over HTTP.
          { from = "host"; host.address = "127.0.0.1"; host.port = 2225; guest.port = 22; proto = "tcp"; }
          # Host loopback only: microvm.nix's default host.address "" makes QEMU
          # bind 0.0.0.0. Its one caller is research-broker.
          { from = "host"; host.address = "127.0.0.1"; host.port = 8123; guest.port = 8000; proto = "tcp"; }
        ];
      };

      environment.systemPackages = with pkgs; [
        bubblewrap
        (python3.withPackages (ps: with ps; [ playwright ]))
        # Headless chromium at the version playwright-python expects, found
        # through $PLAYWRIGHT_BROWSERS_PATH.
        playwright-driver.browsers
      ];

      # Same uid as host jonathan, as in research-agent, so any virtiofs
      # writeback has a stable owner on the host. The login shell is there for
      # debug ssh.
      users.users.scraper = {
        isNormalUser = true;
        uid = hostJonathanUid;
        shell = pkgs.bashInteractive;
        openssh.authorizedKeys.keys = [
          # Operator keys, for debug ssh only; nothing in the data path uses ssh
          # here.
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJTpnxCppc/riWtTthEqc6FDX3tHoJvPkVjiKACOYZUl research-agent-host-key"
          # Lets the feature-vm smoke reach the VM without the agenix-decrypted
          # host key.
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINT9HeHhu82OoNsAHe/QAh116pSEANuZUr1h5m8R8kpp jonathan@dellan"
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINy+08a1zu6ndn5RQ5TDV2uNrXJ+4lPmlcmmWXI8XH/8 jonathan@tuxedo"
        ];
      };

      services.openssh = {
        enable = true;
        hostKeys = [
          { path = "/etc/ssh/keys/ssh_host_ed25519_key"; type = "ed25519"; }
        ];
        settings = {
          PasswordAuthentication = false;
          PermitRootLogin = "no";
        };
      };

      # Listens on 0.0.0.0:8000 inside the VM; only the SLIRP host-loopback
      # forward exposes it. Each render gets a fresh chromium, torn down
      # afterwards.
      systemd.services.scraper-http = {
        description = "Scraper HTTP API: POST /render -> rendered HTML";
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        environment = {
          # Without it playwright looks in ~/.cache/ms-playwright, which the
          # tmpfs $HOME lacks.
          PLAYWRIGHT_BROWSERS_PATH = "${pkgs.playwright-driver.browsers}";
          # Skip Playwright's per-launch host requirements probe; it
          # fails on the headless guest because it shells out to apt.
          PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS = "1";
          SCRAPER_TOKEN_FILE = "/etc/scraper/token";
          SCRAPER_PORT = "8000";
        };
        serviceConfig = {
          User = "scraper";
          ExecStart = "${pkgs.python3.withPackages (ps: with ps; [ playwright ])}/bin/python3 /workspace/scraper/server.py";
          # chromium occasionally hangs; the supervisor is the recovery path.
          Restart = "always";
          RestartSec = "5s";
          # A chromium runaway must not OOM the whole VM.
          MemoryMax = "2G";
        };
      };

      # Stock NixOS firewall only: every base chain hooked at input must accept
      # a packet, so an extra input ruleset beside nixos-fw drops :8000 SYNs
      # that only one of them admits.
      networking.firewall.allowedTCPPorts = [ 8000 ];

      # Every host-forwarded guest TCP port must be open in the guest firewall,
      # or the forward stalls silently. Fails the build.
      assertions = [{
        assertion = lib.all (p:
          p.from or "host" != "host"
          || p.proto or "tcp" != "tcp"
          || builtins.elem p.guest.port config.networking.firewall.allowedTCPPorts
        ) config.microvm.forwardPorts;
        message = "scraper microvm: a TCP forwardPorts guest port is not in networking.firewall.allowedTCPPorts — the hostfwd would stall (see 2026-07-11 incident)";
      }];

      networking.hostName = "scraper";
      # IPv4 only, as in research-agent: AAAA preference would cost each first
      # connect a timeout against a v6 drop.
      networking.enableIPv6 = false;

      system.stateVersion = "25.11";
    };
  };
}
