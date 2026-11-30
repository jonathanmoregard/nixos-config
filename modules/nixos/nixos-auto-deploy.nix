# modules/nixos/nixos-auto-deploy.nix
#
# Single module subsuming github-webhook + nixos-deploy. Pull-based, with
# webhook as latency optimization. See spec at the top of the PR for the
# design + state-machine rationale (poison-latch + ancestor auto-clear,
# manual-hold, generation-tag halt-on-human-touch).
#
# - Idempotent: re-running deploy is no-op if origin/main is unchanged.
# - No re-attempt loop: failed SHAs latched until origin/main advances
#   past them (verified via `git merge-base --is-ancestor`).
# - Respects rollbacks: if the active system profile generation is older
#   than the newest known generation, the service halts. Cleared by
#   running `nixos-rebuild switch` forward (advances the profile to a
#   new latest, drift gone, auto-deploy resumes on next tick).
#
# FETCH / APPLY SPLIT (issue #389)
#
# Applying a configuration needs root; downloading one does not. The
# network-facing half (pack negotiation, pack parsing, object writing)
# runs as the `nixos-fetch` system user in its own sandboxed unit,
# `nixos-deploy-fetch.service`, into a bare repo nobody else writes. Root
# keeps every decision: lock, hold, rollback guard, poison latch,
# last-good, notifications, and the switch itself.
#
# The split only buys anything if root does not apply whatever the fetch
# user hands it, so root never reads a ref, a SHA or a checkout from the
# fetch stage. It works like this:
#
#   1. root reads ONE ref from the remote itself (`git ls-remote`,
#      validated as a 40-hex SHA). That SHA is the deploy decision, and it
#      rests on the same thing today's deploy rests on: TLS to the remote.
#   2. root starts the fetch unit and waits for it.
#   3. root imports exactly that SHA from the fetch user's repo into the
#      root-owned working tree's own object store. The upload-pack on the
#      far end of that local transport runs as nixos-fetch (setpriv), so
#      the fetch user's repo and its config are only ever opened by the
#      fetch user. Git's content addressing binds the SHA to the whole
#      tree and history: the fetch user can withhold objects (a failed
#      tick, retried, never poisoned) but cannot change what the SHA
#      names.
#   4. root refuses to build a working tree that any other uid owns or
#      that is group/world-writable.
#
# Rejected: have root trust the fetch stage's branch tip and check it
# with ancestry plus commit signatures. Commits on main are signed only
# by GitHub's web-flow key, which signs ANY web-made commit on GitHub,
# forks included, so a fork commit on top of main would pass both
# checks. A pinned signing key root could verify offline would let root
# skip step 1's network read entirely; none exists today.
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

  # Root's side of the import runs this as the "remote" upload-pack. It
  # ignores the path git passes and serves only the pinned staging repo,
  # as the fetch user, with no capabilities, so root's git never opens
  # that repo or reads its config.
  #
  # GIT_PROTOCOL is carried across the env reset on purpose: root's own
  # git sets it (version=2), and v2 is what lets root want a SHA that is
  # not the staging repo's advertised tip. Dropping it (found by the VM
  # lane) falls back to v0, where a hostile or merely raced tip makes the
  # import fail. That fails closed, but it breaks the honest path.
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

    # GitHub's published SSH host keys
    # (docs.github.com "GitHub's SSH key fingerprints"). Written to
    # /etc/ssh/ssh_known_hosts, which root's deploy fetch checks with
    # StrictHostKeyChecking=yes. If GitHub rotates a key, the fetch fails
    # loudly; update the key here.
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
        # Hard backstop independent of the in-script `timeout` on the
        # fetch: bounds the ENTIRE run, so a hang anywhere downstream
        # (a `nixos-rebuild switch` wedged on an unreachable substituter,
        # say) can't hold the deploy lock indefinitely the way the
        # 2026-06-14 fetch stall did (17h "activating"). 60min
        # comfortably exceeds any real cached/semi-cached switch; a
        # truly cold full rebuild that needs longer is retried on the
        # next timer tick (more in cache by then).
        #
        # Conscious tradeoff (the alternative — no backstop — reopens the
        # unbounded-wedge hole for every non-fetch hang): on expiry
        # systemd SIGTERMs then SIGKILLs the run. Almost always that
        # lands in the long build phase (harmless — no system change).
        # The narrow risk is a cold build that burns ~59min then gets
        # killed mid `switch-to-configuration`, leaving a half-applied
        # generation. That is recoverable, not bricking:
        # switch-to-configuration is re-entrant, last-good is
        # only written on SUCCESS, so the next tick re-runs switch to the
        # SAME target_sha and re-converges. Net: bounded-wedge +
        # self-healing beats unbounded-wedge.
        TimeoutStartSec = "60min";
      };
    };

    # The network half. Same shape as claude-runtime-deploy's
    # claude-deploy user: a system user with no home, owning only its own
    # state. It can write nothing root builds from (DAC: /etc/nixos is
    # root-owned; sandbox: ProtectSystem=strict besides).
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

    # Webhook receiver — adnanh/webhook (pkgs.webhook) via NixOS module.
    # Templates the HMAC secret from $WEBHOOK_SECRET at request time, no
    # secret in /nix/store. Fires `sudo systemctl start nixos-deploy`
    # exactly the same as the timer would.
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

    # Public ingress for the webhook: Tailscale Funnel on the webhook port,
    # so GitHub reaches https://<host>.<tailnet>.ts.net/hooks/github-deploy.
    # Previously set once by hand (scripts/install.sh phase 6), which left
    # a new host (tuxedo) with a listening webhook nobody could reach —
    # deploys fell back to the hourly timer. Serve config persists in
    # tailscaled state; re-applying it each boot is idempotent.
    #
    # Waits out tailscaled startup. A host that was never
    # `tailscale up`'d (VM, fresh install) is skipped, not failed: there is
    # no ingress to configure until a human authenticates the node.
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
