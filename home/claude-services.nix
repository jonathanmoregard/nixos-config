{ config, lib, pkgs, osConfig ? { }, ... }:
# Claude-related user services. Some run scripts from ~/.claude, so on a fresh
# install they fail at first tick until that is in place.
let
  mintGhToken = import ./github-app-mint.nix { inherit pkgs; };
  brokerSockets = import ../modules/nixos/github-app-broker/sockets.nix;
  # Only a host running the broker can mint; elsewhere (dellan) there is no
  # App key to reach, so no token unit.
  brokerOnHost = osConfig.services.githubAppBroker.enable or false;

  # Bounded wait for the broker's API host after resume (./wait-for-github.nix).
  waitForGithub = import ./wait-for-github.nix { inherit pkgs; };
in
{
  # ReadWritePaths must exist or the unit dies at NAMESPACE (226), and
  # ~/.cache does not survive to a fresh host. host/ plus scope=installation
  # switches mint-gh-token to host mode: a whole-installation App token in
  # host/token for the gh wrapper and git credential helper
  # (home/gh-host-token.nix), 0700 since it is the laptop's only GitHub
  # credential. `f+` rewrites the marker each boot so a hand edit cannot
  # change the scope. mint-gh-token creates the per-org host/<owner>/ dirs
  # itself.
  systemd.user.tmpfiles.rules = [
    "d %h/.cache/gh-tokens 0755 - - -"
    "d %h/.cache/gh-tokens/host 0700 - - -"
    "f+ %h/.cache/gh-tokens/host/scope 0644 - - - installation"
  ];

  # gh-token — rotate GitHub App installation tokens: one per active sandbox,
  # plus the host token every agent on this machine uses. Minted through the
  # App key broker (modules/nixos/github-app-broker); this unit never holds
  # the App key.
  systemd.user.services.gh-token = lib.mkIf brokerOnHost {
    # No custom StartLimit*: the restart backoff below never comes near the
    # default 5-in-10s, and a tighter cap (tried: 4 per 15 min) is tripped by
    # ordinary hand starts (`systemctl --user start gh-token`, vm-base) and
    # then refuses the timer's next tick — the very gap this unit closes.
    Unit.Description = "Rotate GitHub App installation tokens (host + active Claude sandboxes)";
    Service = {
      Type = "oneshot";
      ExecStartPre = "${waitForGithub}/bin/wait-for-github"
        + " ${osConfig.services.githubAppBroker.apiUrl} 90";
      # A transient GitHub or network failure after the wait is retried
      # within minutes, not left until the next 20-min tick: the host token
      # lives 60 min and consumers refuse it at 55, so one missed tick after
      # a long suspend leaves every gh call failing. Backoff 30s → 5min. A
      # lasting failure (broker down, App uninstalled, one sandbox dir with a
      # bad repo_id) keeps the whole unit retrying every 5 min until fixed:
      # each retry reruns the network wait and re-mints EVERY token (two
      # GitHub calls each), well inside the App's rate limit.
      Restart = "on-failure";
      RestartSec = "30s";
      RestartSteps = 3;
      RestartMaxDelaySec = "5min";
      ExecStart = "${mintGhToken}/bin/mint-gh-token %h/.config/github-app/config"
        + " %h/.cache/gh-tokens ${brokerSockets.token}";
      Nice = 5;

      NoNewPrivileges = "yes";
      PrivateTmp = "yes";
      ProtectSystem = "strict";
      ProtectHome = "read-only";
      ReadWritePaths = "%h/.cache/gh-tokens";
      ProtectKernelTunables = "yes";
      ProtectKernelModules = "yes";
      ProtectControlGroups = "yes";
      RestrictSUIDSGID = "yes";
      LockPersonality = "yes";
      MemoryMax = "128M";
      TasksMax = 32;
    };
  };

  systemd.user.timers.gh-token = lib.mkIf brokerOnHost {
    Unit.Description = "Rotate GitHub App tokens every 20 minutes";
    Timer = {
      OnBootSec = "1min";
      # Realtime, not monotonic: the monotonic clock stops in suspend, so after
      # a night asleep the 60-minute host token would stay expired and the
      # fail-closed gh wrapper would refuse every call. An elapse missed in
      # suspend fires on resume.
      OnCalendar = "*:0/20";
      # No Persistent: OnBootSec covers boot.
    };
    Install.WantedBy = [ "timers.target" ];
  };

  # claude-idle-handoff: every 5 minutes, drops a mission.md handoff for
  # Claude Code sessions idle long enough to count as walked away from. The
  # script (~/.claude/scripts/idle-handoff.sh, using session-reflect's
  # reflect.sh) lives in the ~/.claude repo so it can change without a
  # rebuild; only the schedule is declared here.
  systemd.user.services.claude-idle-handoff = {
    Unit = {
      Description = "Claude Code idle handoff — proactive mission.md write for idle sessions";
      After = [ "default.target" ];
    };
    Service = {
      Type = "oneshot";
      # %h expands to $HOME under home-manager's systemd --user.
      ExecStart = "%h/.claude/scripts/idle-handoff.sh";
      Nice = 15;
      IOSchedulingClass = "idle";
      # reflect.sh may make a real claude call; under the 5-minute cadence so
      # runs cannot pile up.
      TimeoutStartSec = 180;
    };
  };

  systemd.user.timers.claude-idle-handoff = {
    Unit.Description = "Run claude-idle-handoff every 5 minutes";
    Timer = {
      OnBootSec = "5min";
      OnUnitActiveSec = "5min";
      # ±30s jitter keeps every 5-min tick from stampeding when several
      # user timers land on the same wall-clock boundary.
      AccuracySec = "30s";
      # Idle-scanner: catching up after a suspend would fire a stale
      # tick against sessions that are no longer idle — skip missed
      # runs and wait for the next natural boundary.
      Persistent = false;
      Unit = "claude-idle-handoff.service";
    };
    Install.WantedBy = [ "timers.target" ];
  };

  # No puller for claude-config: the served tree is
  # /var/lib/claude-runtime/checkout, written by claude-runtime-deploy.service
  # (modules/nixos/claude-runtime-deploy.nix). ~/Repos/claude-config is a dev
  # checkout and is pulled by hand.

  # claude-marketplace-pull: fast-forwards the plugin marketplace clone the
  # harness resolves plugins from, an independent checkout (plugins/ is
  # gitignored in ~/.claude). Fast-forward only: the clone carries an untracked
  # dev overlay, so a refused pull is reported, never forced, reset or stashed;
  # hooks/claude-pull-health.py in the ~/.claude repo reads the status records.
  systemd.user.services.claude-marketplace-pull = {
    Unit = {
      Description = "Fast-forward the Claude plugin marketplace clone to origin";
      After = [ "default.target" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.claude/scripts/claude-pull.sh";
      # Absolute, not %h: systemd expands specifiers in ExecStart= but not in
      # Environment=, so "%h" would arrive literally. tests/base.nix asserts the
      # absolute path and that no "%h" survives here.
      Environment = [
        "CLAUDE_PULL_REPO=${config.home.homeDirectory}/.claude/plugins/marketplaces/jonathanmoregard"
      ];
      Nice = 10;
      IOSchedulingClass = "idle";
      # The script bounds its own fetch at 60s; this is the backstop for a
      # hang anywhere else in the run.
      TimeoutStartSec = 180;
    };
  };

  systemd.user.timers.claude-marketplace-pull = {
    Unit.Description = "Poll origin for merged marketplace PRs every 10 minutes";
    Timer = {
      # OnCalendar: it catches up after suspend, and Persistent= (calendar
      # timers only) after power-off. Offset from the other GitHub pollers so
      # they do not fetch at once.
      OnCalendar = "*:5/10";
      Persistent = true;
      AccuracySec = "1min";
      RandomizedDelaySec = "1min";
      Unit = "claude-marketplace-pull.service";
    };
    Install.WantedBy = [ "timers.target" ];
  };

  # claude-proposals-push: commits and pushes the RSI proposals sink
  # (~/.local/state/claude-proposals) to its private GitHub origin. The script
  # runs gitleaks before every push and fails closed, since proposals can quote
  # a credential seen in a transcript; it takes the intake gate's lock and never
  # forces, rebases or resets (tests/test_claude_proposals_push.sh in ~/.claude).
  #
  # GITLEAKS is a pinned store path: the script refuses to push without a
  # scanner, a user unit does not get the login PATH, and gitleaks lives in the
  # per-user profile.
  systemd.user.services.claude-proposals-push = {
    Unit = {
      Description = "Commit, secret-scan and push the RSI proposals sink to its private remote";
      After = [ "default.target" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.claude/scripts/claude-proposals-push.sh";
      Environment = [ "GITLEAKS=${pkgs.gitleaks}/bin/gitleaks" ];
      Nice = 10;
      IOSchedulingClass = "idle";
      # The script bounds its own steps; this is the backstop, under the
      # 15-minute cadence so ticks cannot overlap.
      TimeoutStartSec = 300;
    };
  };

  systemd.user.timers.claude-proposals-push = {
    Unit.Description = "Push the RSI proposals sink to its private remote every 15 minutes";
    Timer = {
      # Calendar, not monotonic: Persistent= has no effect on
      # OnUnitActiveSec=, and the laptop is usually asleep when the reviewer
      # writes at 03:20. The :07 offset keeps it apart from
      # claude-marketplace-pull (:5/10) on GitHub.
      OnCalendar = "*:7/15";
      Persistent = true;
      AccuracySec = "1min";
      RandomizedDelaySec = "1min";
      Unit = "claude-proposals-push.service";
    };
    Install.WantedBy = [ "timers.target" ];
  };

  # claude-sandbox-proxy — hostname-allowlisted HTTP/HTTPS proxy for Claude
  # sandboxes. Long-running service, started at session login.
  systemd.user.services.claude-sandbox-proxy = {
    Unit = {
      Description = "Hostname-allowlisted HTTP/HTTPS proxy for Claude sandboxes";
      After = [ "network-online.target" ];
      Wants = [ "network-online.target" ];
    };
    Service = {
      Type = "simple";
      ExecStart = "%h/.claude/dev-container/bin/claude-sandbox-proxy";
      Restart = "on-failure";
      RestartSec = 3;
      Environment = "PROXY_PORT=8888";

      NoNewPrivileges = "yes";
      PrivateTmp = "yes";
      ProtectSystem = "strict";
      ProtectHome = "read-only";
      ReadOnlyPaths = "%h/.claude/dev-container";
      ProtectKernelTunables = "yes";
      ProtectKernelModules = "yes";
      ProtectControlGroups = "yes";
      RestrictSUIDSGID = "yes";
      LockPersonality = "yes";
      MemoryMax = "256M";
      TasksMax = 512;
    };
    Install.WantedBy = [ "default.target" ];
  };
}
