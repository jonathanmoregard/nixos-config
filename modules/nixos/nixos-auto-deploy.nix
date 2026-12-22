# Pull-based NixOS auto-deploy from origin/main, with a GitHub webhook as a
# latency optimisation.
#
# - Idempotent: a run with origin/main unchanged is a no-op.
# - A failed SHA stays latched until origin/main advances past it
#   (`git merge-base --is-ancestor`).
# - Respects rollbacks: if the active system generation is older than the
#   newest known one, it halts until a forward `nixos-rebuild switch`.
#
# Fetch and apply are split: the network-facing half runs as `nixos-fetch` in
# nixos-deploy-fetch.service, into a bare repo nobody else writes, and root
# keeps every decision. Root never takes a ref, SHA or checkout from the fetch
# stage:
#   1. root reads one ref from the remote itself (`git ls-remote`, validated as
#      a 40-hex SHA); that SHA is the deploy decision, resting on TLS.
#   2. root starts the fetch unit and waits for it.
#   3. root imports exactly that SHA into its own working tree's object store.
#      The upload-pack on the far end runs as nixos-fetch, so only the fetch
#      user opens its repo. Content addressing means the fetch user can
#      withhold objects (a failed tick, retried) but not change what the SHA
#      names.
#   4. root refuses a working tree another uid owns or that is group- or
#      world-writable.
#
# Trusting the fetch stage's tip plus ancestry and signature checks does not
# work: main's commits are signed by GitHub's web-flow key, which signs any
# web-made commit, forks included.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.nixos-auto-deploy;
  memoryRunner = config.services.buildCoordination.runnerPackage;

  fetchUser = "nixos-fetch";
  fetchStateDir = "/var/lib/nixos-deploy-fetch";
  # The fetch user's bare repo. Only ever opened by the fetch user.
  stagingRepo = "${fetchStateDir}/source.git";

  # Both halves bound their network op the same way. ssh options only
  # apply to an ssh remote; the production remote is HTTPS.
  gitSshCommand = "ssh -o StrictHostKeyChecking=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4${lib.optionalString (cfg.sshKeyFile != null) " -i ${cfg.sshKeyFile} -o IdentitiesOnly=yes"}";

  # Root's side of the import runs this as the "remote" upload-pack: it ignores
  # the path git passes and serves only the staging repo, as the fetch user, so
  # root's git never opens that repo or reads its config. GIT_PROTOCOL survives
  # the env reset: v2 lets root want a SHA that is not the advertised tip, and
  # under v0 an honest import fails whenever the tip has moved.
  uploadPackAsFetchUser = pkgs.writeShellScript "nixos-deploy-upload-pack-as-fetch-user" (import ../../lib/script.nix ./nixos-deploy-upload-pack-as-fetch-user.sh {
    util_linux = pkgs.util-linux;
    fetchUser = fetchUser;
    coreutils = pkgs.coreutils;
    git = pkgs.git;
    stagingRepo = stagingRepo;
  });

  fetchScript = pkgs.writeShellApplication {
    name = "nixos-deploy-fetch";
    runtimeInputs = with pkgs; [ git openssh coreutils ];
    text = import ../../lib/script.nix ./nixos-deploy-fetch.sh {
      fetchStateDir = fetchStateDir;
      stagingRepo = stagingRepo;
      gitSshCommand = lib.escapeShellArg gitSshCommand;
      remote = lib.escapeShellArg cfg.remote;
      heads_branch = lib.escapeShellArg "+refs/heads/${cfg.branch}:refs/heads/${cfg.branch}";
    };
  };

  rebuildStarter = pkgs.writeShellApplication {
    name = "nixos-deploy-rebuild-starter";
    text = builtins.readFile ./nixos-deploy-rebuild-starter.sh;
  };

  deployScript = pkgs.writeShellApplication {
    name = "nixos-deploy";
    runtimeInputs = with pkgs; [
      git
      nix
      nixos-rebuild
      util-linux
      openssh
      coreutils
      gnugrep
      gnused
      gawk
      findutils
    ];
    text = import ../../lib/script.nix ./nixos-deploy.sh {
      workingDir = cfg.workingDir;
      gitSshCommand = lib.escapeShellArg gitSshCommand;
      remote = lib.escapeShellArg cfg.remote;
      heads_branch = lib.escapeShellArg "refs/heads/${cfg.branch}";
      branch = cfg.branch;
      package = config.systemd.package;
      fetchUser = fetchUser;
      uploadPackAsFetchUser = uploadPackAsFetchUser;
      stagingRepo = stagingRepo;
      memoryRunner = memoryRunner;
      rebuildStarter = rebuildStarter;
      flakeAttr = cfg.flakeAttr;
    };
  };
in
{
  options.services.nixos-auto-deploy = {
    enable = lib.mkEnableOption "automated NixOS deploy (timer + optional webhook)";

    workingDir = lib.mkOption {
      type = lib.types.path;
      default = "/etc/nixos";
      description = ''
        Local clone of the deploy repo that root builds from. Must
        already exist as a git repo, entirely root-owned with no
        group/world write: the deploy refuses to build it otherwise.
        Never fetched into from the network; root imports the target
        commit from the unprivileged fetch stage.
      '';
    };

    remote = lib.mkOption {
      type = lib.types.str;
      default = "https://github.com/jonathanmoregard/nixos-config.git";
      description = ''
        Git remote both halves read: root resolves `branch` here
        (`git ls-remote`, one ref), the fetch user downloads objects
        from it. Store-pinned, so nothing on the host can repoint it.
        HTTPS needs no credential because the repo is public.
      '';
    };

    branch = lib.mkOption {
      type = lib.types.str;
      default = "main";
      description = "Branch to track on origin.";
    };

    flakeAttr = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      description = "nixosConfigurations.<flakeAttr> to switch to.";
    };

    pollInterval = lib.mkOption {
      type = lib.types.str;
      default = "hourly";
      description = ''
        systemd OnCalendar expression. With Persistent=true, missed runs
        catch up after suspend/resume or downtime.
      '';
    };

    sshKeyFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        SSH private key, used only when `remote` is an ssh URL (the
        default HTTPS remote ignores it). Both halves pass it to ssh, so
        for an ssh remote it must be readable by the `nixos-fetch` user
        as well as root; a root-only key makes the fetch stage fail
        loudly rather than fall back to anything.
      '';
    };

    notifyUser = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "jonathan";
      description = ''
        Username whose session bus receives `notify-send` calls on
        deploy success/failure. The user gets `linger` enabled so the
        notification path-watcher works even when the desktop session
        hasn't been opened yet (e.g. immediately after boot, before
        first login). Set null to disable notifications entirely.
      '';
    };

    webhook = {
      enable = lib.mkEnableOption "GitHub webhook receiver (latency optimization)";

      port = lib.mkOption {
        type = lib.types.port;
        default = 9091;
        description = "Local port the webhook server listens on.";
      };

      secretFile = lib.mkOption {
        type = lib.types.path;
        description = ''
          File containing `WEBHOOK_SECRET=<hex>` (env-format). Loaded
          via systemd `EnvironmentFile`, exposed to the webhook process,
          and templated into the hook's HMAC check at request time.
          Typical: `config.age.secrets.github-webhook-secret.path`.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [{
      assertion = config.services.buildCoordination.enable;
      message = "services.nixos-auto-deploy requires services.buildCoordination.enable";
    }];

    # GitHub's published SSH host keys, checked by the deploy fetch with
    # StrictHostKeyChecking=yes. If GitHub rotates a key the fetch fails loudly;
    # update it here.
    programs.ssh.knownHosts = {
      github-ed25519 = {
        hostNames = [ "github.com" ];
        publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";
      };
      github-ecdsa = {
        hostNames = [ "github.com" ];
        publicKey = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=";
      };
      github-rsa = {
        hostNames = [ "github.com" ];
        publicKey = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlOhGeYrnZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6JTJ72pcEpEjcYgXkE2YEFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTDkzwDCsw+wqFPGQA179cnfGWOWRVruj16z6XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnztnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kqx5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk=";
      };
    };

    systemd.services.nixos-deploy = {
      description = "NixOS automated deploy from git";
      # The service runs switch-to-configuration itself. Restarting it because
      # its candidate unit changed kills the parent deploy before bookkeeping
      # can record success, then a timer retry collides with the still-running
      # transient switch unit. Let this invocation finish; daemon-reload still
      # installs the candidate unit for the next timer or webhook run.
      restartIfChanged = false;
      path = with pkgs; [ git nixos-rebuild util-linux openssh coreutils gnugrep gnused ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${deployScript}/bin/nixos-deploy";
        StateDirectory = "nixos-deploy";
        # Bounds the whole run, so a hang anywhere (a switch wedged on an unreachable
        # substituter) cannot hold the deploy lock indefinitely. A kill mid
        # switch-to-configuration is recoverable: it is re-entrant and last-good is
        # written only on success, so the next tick re-converges on the same SHA.
        TimeoutStartSec = "60min";
      };
    };

    # The network half: a system user with no home, owning only its own state. It
    # can write nothing root builds from (/etc/nixos is root-owned, and
    # ProtectSystem=strict besides).
    users.groups.${fetchUser} = { };
    users.users.${fetchUser} = {
      isSystemUser = true;
      group = fetchUser;
      home = "/var/empty";
    };

    # No timer and no wantedBy: only nixos-deploy starts this, while
    # holding its lock, after it has decided which SHA it wants.
    systemd.services.nixos-deploy-fetch = {
      description = "nixos-deploy fetch stage (unprivileged)";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        User = fetchUser;
        Group = fetchUser;
        ExecStart = "${fetchScript}/bin/nixos-deploy-fetch";
        StateDirectory = "nixos-deploy-fetch";
        StateDirectoryMode = "0700";
        # The in-script fetch is bounded at 120s; this backstops the rest.
        TimeoutStartSec = 300;
        Nice = 10;
        IOSchedulingClass = "idle";

        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectKernelLogs = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        RestrictSUIDSGID = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        LockPersonality = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        MemoryMax = "1G";
        TasksMax = 64;
      };
    };

    systemd.timers.nixos-deploy = {
      description = "Hourly poll for new origin/main";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.pollInterval;
        Persistent = true;
        RandomizedDelaySec = "5m";
      };
    };

    # Webhook receiver (adnanh/webhook). The HMAC secret is templated from
    # $WEBHOOK_SECRET at request time, never in the store. It starts nixos-deploy
    # exactly as the timer does.
    services.webhook = lib.mkIf cfg.webhook.enable {
      enable = true;
      enableTemplates = true;
      ip = "127.0.0.1";
      port = cfg.webhook.port;
      hooksTemplated = {
        github-deploy = ''
          {
            "id": "github-deploy",
            "execute-command": "/run/wrappers/bin/sudo",
            "pass-arguments-to-command": [
              { "source": "string", "name": "/run/current-system/sw/bin/systemctl" },
              { "source": "string", "name": "start" },
              { "source": "string", "name": "--no-block" },
              { "source": "string", "name": "nixos-deploy.service" }
            ],
            "trigger-rule": {
              "and": [
                {
                  "match": {
                    "type": "payload-hmac-sha256",
                    "secret": "{{ getenv "WEBHOOK_SECRET" }}",
                    "parameter": { "source": "header", "name": "X-Hub-Signature-256" }
                  }
                },
                {
                  "match": {
                    "type": "value",
                    "value": "refs/heads/${cfg.branch}",
                    "parameter": { "source": "payload", "name": "ref" }
                  }
                }
              ]
            }
          }
        '';
      };
    };

    # Public ingress for the webhook: Tailscale Funnel, so GitHub reaches
    # https://<host>.<tailnet>.ts.net/hooks/github-deploy. Re-applied each boot,
    # which is idempotent. A host never `tailscale up`'d (VM, fresh install) is
    # skipped, not failed.
    systemd.services.nixos-deploy-funnel = lib.mkIf (cfg.webhook.enable && config.services.tailscale.enable) {
      description = "Tailscale Funnel ingress for the deploy webhook";
      after = [ "tailscaled.service" "network-online.target" ];
      wants = [ "tailscaled.service" "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      path = [ config.services.tailscale.package pkgs.jq pkgs.coreutils ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = "6min";
      };
      script = import ../../lib/script.nix ./tailscale.sh {
        port = toString cfg.webhook.port;
      };
    };

    # EnvironmentFile feeds WEBHOOK_SECRET into the webhook process env so
    # the {{ getenv "WEBHOOK_SECRET" }} template resolves at request time.
    systemd.services.webhook = lib.mkIf cfg.webhook.enable {
      serviceConfig.EnvironmentFile = cfg.webhook.secretFile;
    };

    # Sudoers grant: the `webhook` system user (created by services.webhook)
    # can start nixos-deploy.service NOPASSWD. Pinned to exact argv so the
    # grant doesn't widen.
    security.sudo.extraRules = lib.optional cfg.webhook.enable {
      users = [ "webhook" ];
      commands = [{
        command = "/run/current-system/sw/bin/systemctl start --no-block nixos-deploy.service";
        options = [ "NOPASSWD" ];
      }];
    };

    # Linger so the notification user-bus is alive at boot, before any
    # graphical login — otherwise the very first deploy after a reboot
    # has no D-Bus session to send to.
    users.users.${cfg.notifyUser}.linger = lib.mkIf (cfg.notifyUser != null) true;

    # User-bus notification chain. PathChanged fires once per deploy on
    # close-after-write (the deploy script's `touch`), so the flag file
    # can persist between runs without retriggering. PathExists would
    # busy-loop while the file exists.
    systemd.user.paths = lib.mkIf (cfg.notifyUser != null) {
      nixos-deploy-notify-success = {
        wantedBy = [ "default.target" ];
        pathConfig.PathChanged = "/var/lib/nixos-deploy/notify-success";
      };
      nixos-deploy-notify-failure = {
        wantedBy = [ "default.target" ];
        pathConfig.PathChanged = "/var/lib/nixos-deploy/notify-failure";
      };
    };

    systemd.user.services = lib.mkIf (cfg.notifyUser != null) {
      nixos-deploy-notify-success = {
        description = "Desktop notification: nixos-deploy success";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = pkgs.writeShellScript "deploy-notify-success" (import ../../lib/script.nix ./deploy-notify-success.sh {
            coreutils = pkgs.coreutils;
            libnotify = pkgs.libnotify;
          });
        };
      };
      nixos-deploy-notify-failure = {
        description = "Desktop notification: nixos-deploy failure";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = pkgs.writeShellScript "deploy-notify-failure" (import ../../lib/script.nix ./deploy-notify-failure.sh {
            coreutils = pkgs.coreutils;
            libnotify = pkgs.libnotify;
          });
        };
      };
    };
  };
}
