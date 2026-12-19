# modules/nixos/claude-runtime-deploy.nix
#
# Continuous delivery for the tree that ~/.claude is SERVED FROM, kept
# deliberately separate from the tree it is DEVELOPED IN.
#
# WHY THIS EXISTS
#
# claude-runtime-mounts.nix projects a runtime subset of the claude-config
# repository into ~/.claude with read-only bind mounts. Until this module, the
# source of those mounts was ~/Repos/claude-config — a DEV checkout. Jonathan's
# objection, 2026-10-27, and it is correct: "In my mind, Repos/claude-config is
# the dev version, and .claude is the deployed artefact. Real weird for
# production to depend on dev." Concretely: a `git switch`, a half-finished
# edit or an interrupted `git submodule update` in that checkout changed what
# every running agent read, instantly, with no deploy step and nothing to roll
# back to.
#
# So the serving source moves here, to a clone that only this unit writes:
#
#   /var/lib/claude-runtime/checkout   the served tree, owned by claude-deploy
#   /var/lib/claude-runtime/state      claude-pull's health records, 0755 so
#                                      jonathan's SessionStart hook can read
#                                      them without reaching into a .git dir
#
# ~/Repos/claude-config goes back to being purely a development checkout: it is
# where worktrees are cut and PRs are made, and nothing reads it at runtime.
#
# WHY A DEDICATED SYSTEM USER RATHER THAN ROOT
#
# Against jonathan — and against the agents that run as him — root and
# claude-deploy are the SAME discretionary access control: neither is writable
# by him, both serve content he can only read. The difference is upstream: this
# unit fetches from the network and then runs `git submodule update`, and root
# is not the identity that should be doing that. Keeping the fetch unprivileged
# is ordinary systemd practice and costs nothing here, because the repository
# is PUBLIC and the deployer therefore needs no credentials at all.
#
# `DynamicUser` was considered and rejected: it can re-chown its StateDirectory
# on every start, and this tree is ~128 MB with two submodules.
#
# The precedent on this host points the other way — nixos-deploy.service
# fetches as root — and that is NOT a justification, per the directive Jonathan
# set the same day: measured empirics first, then researched best practice,
# then existing patterns in these repos, and "an existing pattern is NOT a
# justification; it is at most a data point, and may itself be the thing that
# needs changing". The same fetch/apply split is worth doing for /etc/nixos and
# is filed as its own issue; activation genuinely needs root, the fetch does
# not.
#
# WHY THE EXEC'D SCRIPT IS NOT %h/.claude/scripts/claude-pull.sh
#
# The user unit this replaces ran exactly that (home/claude-services.nix), and
# carrying it into a system unit would have been a privilege escalation with
# extra steps: `%h` expands to the SERVICE MANAGER's home and ignores `User=`,
# and ~/.claude/scripts is a jonathan-owned symlink. Retarget that symlink —
# an agent can, it is in his own home — and the deployer executes
# agent-authored code, which then has write access to the serving tree this
# module exists to protect. Found by review, 2026-10-27.
#
# What runs instead is a store-pinned wrapper that does the one thing the
# served tree cannot do for itself (bootstrap its own clone) and then execs
# the puller FROM THE DEPLOY TREE at an absolute path, after checking that the
# file is owned by this unit's own user and not group- or world-writable. That
# keeps the 400-line puller where it is maintained and tested — in
# claude-config, iterating on its own cadence without a rebuild per tweak,
# which is why it was never pinned into the store — while removing every path
# jonathan can influence from the exec chain.
#
# WHAT THIS IS NOT
#
# It is not enforcement against Jonathan, and nothing here should be read as
# claiming otherwise. ~/.claude stays his: he can move it aside (bind mounts
# travel with a rename), replace a per-entry symlink with a real directory (the
# links unit is non-clobbering by design and will report it, not fight it), and
# settings.json stays writable. Unprivileged user namespaces are available on
# this host (/proc/sys/user/max_user_namespaces = 253489, measured), so a
# process running as him can shadow any of these paths for its own children.
# What this module buys is that the SERVING TREE no longer moves by accident,
# by a mis-aimed agent, or by a dev-side git operation — which is the failure
# mode that actually happens. Closing the rest needs ~/.claude outside his DAC
# plus managed settings, which is deployment-channel work and explicitly out of
# scope.
{ config, lib, pkgs, ... }:

let
  # The consumer of the projection. Named once: the state directory has to be
  # readable by this user, and the assertion below checks they exist.
  consumer = "jonathan";

  deployUser = "claude-deploy";

  runtimeRoot = "/var/lib/claude-runtime";
  checkout = "${runtimeRoot}/checkout";
  stateRoot = "${runtimeRoot}/state";

  # HTTPS rather than SSH precisely because the repository is public: an
  # unauthenticated fetch means this unit holds no credential, so there is no
  # key to leak and nothing to rotate. A fetch that suddenly needs auth is a
  # sign the remote changed, and should fail rather than silently find a key.
  remote = "https://github.com/jonathanmoregard/claude-config.git";

  # The puller inside the served tree. Relative so the path appears once.
  pullerRelative = "runtime/scripts/claude-pull.sh";

  deployScript = pkgs.writeShellApplication {
    name = "claude-runtime-deploy";
    # These are the PULLER's dependencies as much as this wrapper's, and the
    # list is not guesswork: a systemd SYSTEM service does not get
    # /run/current-system/sw/bin on PATH. Measured in the feature VM
    # 2026-10-27 — the inherited default is systemd's compiled-in set
    # (e2fsprogs, btrfs-progs, dosfstools, util-linux-MINIMAL, openssh,
    # systemd), and util-linux-minimal ships no `flock`. util-linux is here for
    # that one binary; gnused and gnugrep because the puller uses them on its
    # normal path; python3 because its settings-carry branch is otherwise
    # skipped by a `command -v` guard, which is a silent change in behaviour
    # rather than an error.
    runtimeInputs = with pkgs; [
      bash
      coreutils
      git
      openssh
      util-linux
      gnused
      gnugrep
      python3
      # getent is its own derivation, not part of coreutils or glibc's bin
      # output here. The puller's offline probe is `timeout 5 getent ahosts
      # github.com`, and a 127 from that reads as "this host is offline": the
      # tick exits 0 AND skips the counter behind the six-strike
      # fetch-failure alert, so a broken remote on an online host would be
      # unreportable. Found in review 2026-10-28, same shape as flock.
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
      # Store-pinned, and no `%h` anywhere: see the header. This is the only
      # path in the exec chain, and it is immutable.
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
      # Calendar rather than monotonic: the monotonic clock stops during
      # suspend, so a calendar elapse that passed while the laptop slept fires
      # on resume where OnUnitActiveSec would wait out its whole interval.
      # Persistent= covers the other gap — time this timer was inactive, i.e.
      # the machine powered off — and only applies to calendar timers.
      OnCalendar = "*:0/10";
      Persistent = true;
      AccuracySec = "1min";
      RandomizedDelaySec = "1min";
      Unit = "claude-runtime-deploy.service";
    };
    # Enabled from the start, unlike the user timer it replaces. That timer
    # had to be held off because it pulled the relocated runtime/ layout into
    # the LIVE ~/.claude before any mount existed; this one only ever writes
    # its own clone, which nothing reads until the cutover marker is created.
    # Having it running beforehand is in fact required: the clone must exist
    # and be verified before the marker goes in.
    wantedBy = [ "timers.target" ];
  };
}
