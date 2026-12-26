# Continuous delivery for the tree ~/.claude is served from, kept apart from
# the dev checkout (~/Repos/claude-config) so a `git switch` or a half-done
# edit there never changes what running agents read.
#
# Runs as claude-deploy, not root: it fetches from the network and runs
# `git submodule update`, and the public repo needs no credentials. Not
# DynamicUser, which can re-chown its StateDirectory (~128 MB) on every start.
#
# It does not exec %h/.claude/scripts/claude-pull.sh: %h is the service
# manager's home whatever User= says, and that symlink is jonathan's, so an
# agent could retarget it. A store-pinned wrapper bootstraps the clone and
# execs the puller from the deploy tree, after checking it is owned by the
# deploy user and not group- or world-writable.
#
# Not enforcement against jonathan: he can move ~/.claude aside or shadow its
# paths in a user namespace. It keeps the serving tree from moving by accident.
{ config, lib, pkgs, ... }:

let
  # The consumer of the projection. Named once: the state directory has to be
  # readable by this user, and the assertion below checks they exist.
  consumer = "jonathan";

  deployUser = "claude-deploy";

  runtimeRoot = "/var/lib/claude-runtime";
  checkout = "${runtimeRoot}/checkout";
  stateRoot = "${runtimeRoot}/state";

  # HTTPS: the repository is public, so this unit holds no credential. A fetch
  # that needs auth should fail, not find a key.
  remote = "https://github.com/jonathanmoregard/claude-config.git";

  # The puller inside the served tree. Relative so the path appears once.
  pullerRelative = "runtime/scripts/claude-pull.sh";

  deployScript = pkgs.writeShellApplication {
    name = "claude-runtime-deploy";
    # The puller's dependencies too: a system service gets no
    # /run/current-system/sw/bin on PATH. util-linux for flock; python3 because the
    # puller silently skips its settings-carry branch without it.
    runtimeInputs = with pkgs; [
      bash
      coreutils
      git
      openssh
      util-linux
      gnused
      gnugrep
      python3
      # getent is its own derivation. The puller's offline probe runs `timeout 5
      # getent ahosts github.com`; a 127 there reads as offline, which skips the
      # fetch-failure alert counter.
      getent
    ];
    text = import ../../lib/script.nix ./claude-runtime-deploy.sh {
      consumer = consumer;
      runtimeRoot = runtimeRoot;
      checkout = lib.escapeShellArg checkout;
      stateRoot = lib.escapeShellArg stateRoot;
      remote = lib.escapeShellArg remote;
      pullerRelative = lib.escapeShellArg pullerRelative;
      deployUser = deployUser;
      bash = pkgs.bash;
    };
  };
in
{
  assertions = [
    {
      assertion = config.users.users.${consumer}.isNormalUser or false;
      message =
        "claude-runtime-deploy: ${consumer} must be a normal local user — the"
        + " state directory is published for that account to read";
    }
  ];

  users.groups.${deployUser} = { };
  users.users.${deployUser} = {
    isSystemUser = true;
    group = deployUser;
    # The deployer has no business having a home; HOME is set to the runtime
    # root inside the script so git cannot wander into a real one.
    home = "/var/empty";
  };

  # 0755 on both, so the read-only binds serve ${consumer} and the SessionStart
  # hook can read the health record. The checkout itself is created by the
  # clone under `umask 022`, which lands on the same modes.
  systemd.tmpfiles.rules = [
    "d ${runtimeRoot} 0755 ${deployUser} ${deployUser} -"
    "d ${stateRoot} 0755 ${deployUser} ${deployUser} -"
  ];

  # claude-config's settings.json is also Claude Code managed policy, read
  # straight from the clone, so a repo's .claude/settings*.json cannot weaken
  # its sandbox, hooks, env, or deny and ask rules. Claude Code accepts the
  # link because no folder on the way is writable by ${consumer}.
  environment.etc."claude-code/managed-settings.d/60-claude-config.json".source =
    "${checkout}/runtime/settings.json";

  systemd.services.claude-runtime-deploy = {
    description = "Fast-forward the claude-config deploy clone that ~/.claude is served from";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      User = deployUser;
      Group = deployUser;
      # Store-pinned, no `%h`: the only path in the exec chain, and immutable.
      ExecStart = "${deployScript}/bin/claude-runtime-deploy";

      # Background maintenance — never compete with an interactive session.
      Nice = 10;
      IOSchedulingClass = "idle";
      # The puller bounds its own fetch at 60s; this is the backstop for a
      # hang anywhere else, kept well under the 10-minute cadence so a wedged
      # tick cannot overlap the next one.
      TimeoutStartSec = 300;

      ProtectSystem = "strict";
      ProtectHome = true;
      ReadWritePaths = [ runtimeRoot ];
      PrivateTmp = true;
      NoNewPrivileges = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      MemoryMax = "1G";
      TasksMax = 64;
    };
  };

  systemd.timers.claude-runtime-deploy = {
    description = "Poll origin for merged claude-config PRs every 10 minutes";
    timerConfig = {
      # Calendar, not monotonic: the monotonic clock stops in suspend, so
      # OnUnitActiveSec would wait out its whole interval after resume. Persistent=
      # (calendar timers only) catches up on time powered off.
      OnCalendar = "*:0/10";
      Persistent = true;
      AccuracySec = "1min";
      RandomizedDelaySec = "1min";
      Unit = "claude-runtime-deploy.service";
    };
    # Not gated on the cutover marker: it writes only its own clone, and the clone
    # must exist and be verified before the marker goes in.
    wantedBy = [ "timers.target" ];
  };
}
