{ config, lib, pkgs, ... }:
# Feature VM overrides for every workstation host, active only in
# `config.system.build.vm` (virtualisation.vmVariant), never the real system.
#
# Driven by scripts/feature-vm.sh (`nix run .#feature-vm -- --help`), which
# exports the host shares and decides per boot what the guest may see.
#
# The VM never receives a host or user key: every agenix secret is a throwaway
# fixture. The real ones are encrypted to each machine's host key anyway.
let
  # A real-shaped App key (shared with the test lanes), so the GitHub App
  # broker runs here whether or not the host's ciphertext exists yet.
  githubAppKeyFixture = import ../../tests/lib/github-app-key-fixture.nix { inherit pkgs; };

  # Every other secret gets a throwaway ciphertext for an identity minted here,
  # so agenix activates and services find their files. The identity is
  # world-readable in the store and opens nothing else.
  fixtureSecretNames = lib.subtractLists [ "github-app-key" ]
    (builtins.attrNames config.age.secrets);
  fixtures = pkgs.runCommand "feature-vm-secrets"
    {
      nativeBuildInputs = [ pkgs.age pkgs.openssh ];
      names = fixtureSecretNames;
    } (builtins.readFile ./feature-vm-secrets.sh);

  # A fixed sshd host key for the VM, so the launcher can pin it
  # (StrictHostKeyChecking=yes against its own known_hosts) instead of
  # trusting whatever answers on localhost:2222. World-readable in the
  # store, which is fine: it identifies a throwaway VM and nothing else.
  sshHostKey = pkgs.runCommand "feature-vm-ssh-host-key"
    { nativeBuildInputs = [ pkgs.openssh ]; } ''
      mkdir -p "$out"
      ssh-keygen -q -t ed25519 -N "" -C "feature-vm" -f "$out/ssh_host_ed25519_key"
    '';
in
{
  virtualisation.vmVariant = {
    services.openssh.hostKeys = lib.mkForce [
      { path = "/etc/ssh/feature-vm_host_ed25519_key"; type = "ed25519"; }
    ];
    # `mode` makes etc copy the file (root-owned 0600, as sshd requires)
    # rather than symlink into the store.
    environment.etc."ssh/feature-vm_host_ed25519_key" = {
      source = "${sshHostKey}/ssh_host_ed25519_key";
      mode = "0600";
    };
    # The launcher builds this to write its known_hosts entry.
    system.build.featureVmHostKey = sshHostKey;

    # Physical-host pressure thresholds exceed this disposable VM's entire
    # disk. Scale them so a normal build does not trigger GC immediately.
    nix.settings = {
      min-free = 128 * 1024 * 1024;
      max-free = 1024 * 1024 * 1024;
    };

    virtualisation = {
      memorySize = 4096;
      cores = 4;
      diskSize = 20000;

      # Keep the QEMU window for direct tty/X use; pass `-display none` at
      # invocation for headless runs.
      graphics = true;

      forwardPorts = [
        {
          from = "host";
          # Loopback only. Unset, QEMU's hostfwd listens on every
          # interface; the guest holds a copy of the host user's ssh key.
          host.address = "127.0.0.1";
          host.port = 2222;
          guest.port = 22;
        }
      ];

      # qemu-vm.nix always exports two more 9p shares, xchg and shared,
      # backed by a writable directory under the launcher's run dir and
      # with no read-only option. Point both at an empty store path: the
      # host user cannot write there, so the guest cannot either, in any
      # mode.
      sharedDirectories.xchg.source = lib.mkForce "${pkgs.emptyDirectory}";
      sharedDirectories.shared.source = lib.mkForce "${pkgs.emptyDirectory}";

      # Host shares, exported by the launcher's QEMU_OPTS (mount tags
      # worktrees, research-agent) so it can make them read-only.
      # The mounts live in `virtualisation.fileSystems` because qemu-vm.nix
      # overrides the top-level `fileSystems` wholesale with `mkVMOverride`.
      # Mapping is by host UID — host `jonathan` maps to VM `jonathan`.
      fileSystems."/mnt/worktrees" = {
        device = "worktrees";
        fsType = "9p";
        options = [
          "trans=virtio"
          "version=9p2000.L"
          "msize=131072"
          "x-systemd.requires=modprobe@9pnet_virtio.service"
        ];
      };

      # Read-only at a staging path, copied to local disk by
      # feature-vm-research-agent-copy: the inner microvms share it over virtiofs,
      # and virtiofs on top of 9p fails every open() with EOPNOTSUPP.
      fileSystems."/mnt/research-agent-src" = {
        device = "research-agent";
        fsType = "9p";
        options = [
          "trans=virtio"
          "version=9p2000.L"
          "msize=131072"
          "ro"
          "x-systemd.requires=modprobe@9pnet_virtio.service"
        ];
      };
    };

    # Local copy of the research-agent checkout for the inner microvms.
    # Reports they write land in this copy, not on the host. To pick up
    # host-side edits without a reboot, `sudo systemctl restart` this unit.
    systemd.services.feature-vm-research-agent-copy = {
      description = "Copy the 9p research-agent checkout to local disk for the microvms";
      wantedBy = [ "multi-user.target" ];
      requiredBy = [
        "microvm-virtiofsd@research-agent.service"
        "microvm-virtiofsd@scraper.service"
      ];
      before = [
        "microvm-virtiofsd@research-agent.service"
        "microvm-virtiofsd@scraper.service"
      ];
      unitConfig.RequiresMountsFor = [ "/mnt/research-agent-src" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # Root: the 9p export is mapped-xattr, so the VM sees host ownership and modes
        # (most reports are 0600). Root bypasses the VM-side check; the host side still
        # reads as the qemu process's user. --chown hands the copy to jonathan.
        User = "root";
      };
      path = [ pkgs.rsync ];
      # reports/_quarantine/ stays an empty directory; its contents are never copied.
      # The anchored exclude matches the directory itself, so rsync never opens it
      # (an include-dir plus exclude-contents pair still lists it). The mkdir
      # recreates it.
      script = builtins.readFile ./feature-vm-research-agent-copy.sh;
    };

    # agenix opens only fixtures here: the GitHub App key the broker signs
    # with, and the generic ones above.
    age.identityPaths = lib.mkForce [
      "${fixtures}/id_ed25519"
      "${githubAppKeyFixture}/id_ed25519"
    ];
    age.secrets = lib.genAttrs fixtureSecretNames (n: {
      file = lib.mkForce "${fixtures}/${n}.age";
    });
    services.githubAppBroker.keyCiphertext =
      lib.mkForce "${githubAppKeyFixture}/github-app-key.age";

    users.users.jonathan = {
      openssh.authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINT9HeHhu82OoNsAHe/QAh116pSEANuZUr1h5m8R8kpp jonathan@dellan"
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINy+08a1zu6ndn5RQ5TDV2uNrXJ+4lPmlcmmWXI8XH/8 jonathan@tuxedo"
      ];

      # No uid override: vmVariant re-evaluates the host config, so the
      # VM's jonathan keeps the host's pinned uid and writes on the
      # /mnt/worktrees 9p share land as the host-side owner.

      # Lets jonathan list /run/agenix/ (0750 root:keys); the secrets stay 0400.
      extraGroups = [ "keys" ];
    };

    # The launcher's guestfwd (--agent, --trusted) answers on 10.0.2.100:443
    # and connects to the real api.anthropic.com, so pin the name there.
    # In locked mode nothing listens and the connection is refused.
    networking.hosts."10.0.2.100" = [ "api.anthropic.com" ];

    # `feature-vm --agent up` copies a Claude token here (tmpfs) after
    # boot. /etc/zshenv runs for every zsh, including `feature-vm run`'s
    # non-interactive ssh commands. Non-essential traffic (telemetry, error
    # reports, auto-update) is off: api.anthropic.com is the only route out.
    environment.shellInit = ''
      if [ -r /run/feature-vm-agent/token ]; then
        CLAUDE_CODE_OAUTH_TOKEN="$(cat /run/feature-vm-agent/token)"
        export CLAUDE_CODE_OAUTH_TOKEN
        export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
      fi
    '';

    # Console login for the QEMU window before SSH is up.
    users.users.jonathan.initialPassword = lib.mkForce "featurevm"; # pragma: allowlist secret

    # `feature-vm run` / `apply` drive the VM over non-interactive ssh, and
    # the VM is disposable (-snapshot), so sudo needs no password here.
    security.sudo.wheelNeedsPassword = lib.mkForce false;

    # Production-only services: they need real secrets or the host's identity, or
    # slow the boot. The tests/*.nix lanes are the prod-parity gate.
    services.nixos-auto-deploy.enable = lib.mkForce false;
    services.tailscale.enable = lib.mkForce false;

    # /home/jonathan/Repos needs to exist before the 9p mount lands.
    systemd.tmpfiles.rules = [
      "d /home/jonathan/Repos 0755 jonathan users -"
    ];

    # Autologin so smoke tests can drive the desktop via QMP send-key;
    # tests/lib/common.nix does the same.
    services.displayManager.autoLogin = {
      enable = lib.mkForce true;
      user = "jonathan";
    };
  };
}
