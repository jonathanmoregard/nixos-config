{ config, lib, pkgs, ... }:
# research-agent microVM: microvm.nix turns this into
# microvm@research-agent.service; in the guest, nftables → dnsmasq → sshd.
# Egress is an IP allowlist the guest's resolver fills per lookup
# (research-agent-egress.nix), so an offline host gives a reachable VM whose
# outbound calls fail at name resolution. The host MCP server reaches the VM by
# ssh on 127.0.0.1:2223; bwrap inside the VM isolates each call.
let
  # Captured here: inside the guest module below, `config` is the guest's.
  hostJonathanUid = config.users.users.jonathan.uid;
  researchAgentSrc = pkgs.research-agent-mcp.src;
in
{
  # microvm.nix restarts the VM only when the guest toplevel changes,
  # which a share-source bump does not.
  systemd.services."microvm@research-agent".restartTriggers = [ researchAgentSrc ];

  imports = [ ./microvm-store-disk.nix ];

  microvm.vms.research-agent = {
    # Fully declarative (`config` inline). The host module already injects the
    # guest microvm module, so importing it again defines microvm.runner.qemu
    # twice; `flake` cannot be set together with `config`.
    config = { config, pkgs, ... }: {

      imports = [ ./research-agent-egress.nix ];

      microvm = {
        hypervisor = "qemu";
        # Built at VM start by microvm-store-disk.nix, so no closure carries it.
        storeDisk = lib.mkForce "/var/lib/microvm-store-disks/research-agent.erofs";
        vcpu = 2;
        # NOT 2048: qemu's microvm machine type serves a corrupt DSDT
        # when guest RAM ends exactly at the 2 GiB split boundary
        # (microvm-nix/microvm.nix#171, open since 2023). The guest
        # kernel busy-spins in acpi_tb_checksum before init — sshd
        # never starts, one host core pins at 100%, and the sshd
        # watchdog restart-loops forever. Latent until PR #111 added
        # the 4th virtiofs share (scraper-token), which grew the DSDT
        # enough to shift table placement into the bad region.
        # Empirically bounded 2026-06-05: 2047/2049/2560/3072/4096 all
        # emit a clean DSDT and boot; only exactly 2048 corrupts. 6144 is
        # well clear of that boundary. acpi=off is NOT a workaround
        # (drops the PCIe bridge; all virtio-*-pci devices fail).
        #
        # 4096 (was 6144): 6144 was over-sized. The 2026-07-31 4-concurrent
        # Opus/deep load test measured guest peak VmRSS at 1268 MiB (21% of
        # 6144); the earlier 2-concurrent cgroup measurement (in
        # research-agent/mcp_server/server.py comment above _VM_SLOTS_DEFAULT)
        # extrapolates ~0.43 GB per concurrent call, so the companion PR
        # bumping the slot cap to 6 (jonathanmoregard/research-agent#20)
        # projects peak baseline + 6*0.43 ≈ 3.3 GB. 4096 MiB gives ~+20%
        # buffer over that projected peak. Frees 2 GiB back to the host —
        # the OOM incident that motivated the swap+zram PR (#152) was
        # exactly this class of oversubscription. Still well clear of the
        # 2048 DSDT-corruption boundary noted above.
        #
        # 4224 (was 4096), 2026-10-04: research-agent now runs 2 concurrent
        # slots with a 1536 MiB per-call memguard cap, and its sizing
        # invariant `slots * cap + guest_base <= mem` needs
        # 2 * 1536 + ~1100 = 4172 MiB (research-agent scripts/lib/memguard.sh,
        # tests/test_memguard.py). 6 slots x 1536 MiB had broken it, so the
        # per-call cap could not stop VM-wide reclaim. Not near 2048.
        mem = 4224;

        shares = [
          {
            # The source the host research-agent-mcp server is built from, so
            # host and guest never skew. The string context is dropped because
            # microvm.nix keys a host tmpfiles rule by share source, an
            # attribute name; the restart trigger keeps the path in the host
            # closure.
            source = builtins.unsafeDiscardStringContext "${researchAgentSrc}";
            mountPoint = "/workspace";
            tag = "workspace";
            proto = "virtiofs";
            # Read-only so a prompt-injected agent cannot rewrite its own
            # CLAUDE.md, shims or scripts on the host. microvm.nix shares
            # default to readOnly = false.
            readOnly = true;
          }
          {
            # RW: the agent writes one report file per call, which the host MCP
            # server reads after the agent exits.
            source = "/home/jonathan/Repos/research-agent/reports";
            mountPoint = "/out";
            tag = "out";
            proto = "virtiofs";
          }
          {
            # Persists the VM's host keys, so the host's accept-new known_hosts
            # pin stays valid across VM reboots. Host side:
            # systemd.tmpfiles.rules in profiles/workstation/default.nix.
            source = "/var/lib/research-agent/vm-ssh";
            mountPoint = "/etc/ssh/keys";
            tag = "ssh-keys";
            proto = "virtiofs";
          }
          {
            # PRV and Bolagsverket SQLite indexes. RW: run-agent.sh points
            # PRV_CACHE_DIR / BOLAGSVERKET_CACHE_DIR here, so the large PRV index
            # survives across calls instead of filling a RAM tmpfs. An injected agent
            # can poison the indexes but gains no host code execution, as with /out.
            # Host side: profiles/workstation/default.nix.
            source = "/var/lib/research-agent/tool-cache";
            mountPoint = "/tool-cache";
            tag = "tool-cache";
            proto = "virtiofs";
          }
          # No scraper-token share: research-broker holds the bearer. A change
          # in share count changes the DSDT layout (see `mem`), so it needs a
          # real boot of the VM.
        ];

        interfaces = [
          {
            type = "user";
            id = "qemu0";
            mac = "02:00:00:00:00:01";
          }
        ];

        forwardPorts = [
          # Host loopback only: microvm.nix's default host.address ("")
          # makes QEMU bind 0.0.0.0. The host MCP server dials 127.0.0.1.
          { from = "host"; host.address = "127.0.0.1"; host.port = 2223; guest.port = 22; proto = "tcp"; }
        ];
      };

      environment.systemPackages = with pkgs; [
        bubblewrap
        claude-code
        codex
        (python3.withPackages (ps: with ps; [ curl-cffi ]))
      ];

      # Same uid as host jonathan so virtiofs ownership lines up; otherwise the
      # host MCP server cannot unlink what the agent writes to /out.
      users.users.agent = {
        isNormalUser = true;
        uid = hostJonathanUid;
        shell = pkgs.bashInteractive;
        openssh.authorizedKeys.keys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJTpnxCppc/riWtTthEqc6FDX3tHoJvPkVjiKACOYZUl research-agent-host-key"
          # Operator keys, for debug ssh only. They let the feature-vm smoke
          # reach the VM without research-agent-host-key, which feature-vm
          # cannot decrypt.
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINT9HeHhu82OoNsAHe/QAh116pSEANuZUr1h5m8R8kpp jonathan@dellan"
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINy+08a1zu6ndn5RQ5TDV2uNrXJ+4lPmlcmmWXI8XH/8 jonathan@tuxedo"
        ];
      };

      services.openssh = {
        enable = true;
        # Persisted across boots via the virtiofs ssh-keys share.
        hostKeys = [
          { path = "/etc/ssh/keys/ssh_host_ed25519_key"; type = "ed25519"; }
        ];
        settings = {
          PasswordAuthentication = false;
          PermitRootLogin = "no";
        };
      };

      # sshd, the host MCP's only way in, never serves without the firewall: a
      # ruleset that failed to load means no agent runs, not one with an open
      # output chain. It does not wait for DNS; there is nothing to pre-resolve.
      systemd.services.sshd = {
        after = [ "nftables.service" "dnsmasq.service" ];
        requires = [ "nftables.service" ];
        bindsTo = [ "nftables.service" ];
        wants = [ "dnsmasq.service" ];
      };

      # SLIRP uplink: the default DHCP network minus the offered DNS server
      # (this one sorts first), because resolved must ask only dnsmasq or its
      # answers never reach the egress set (research-agent-egress.nix).
      systemd.network.networks."10-uplink" = {
        matchConfig.Type = "ether";
        networkConfig.DHCP = "ipv4";
        dhcpV4Config.UseDNS = false;
      };

      networking.hostName = "research-agent";

      # The egress set and nftset cover IPv4 only. With a v6 resolver the agent
      # would try AAAA first and wait for each first connect to time out against
      # the drop policy.
      networking.enableIPv6 = false;

      system.stateVersion = "25.11";
    };
  };
}
