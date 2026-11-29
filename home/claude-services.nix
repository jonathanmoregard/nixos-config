{ config, lib, pkgs, osConfig ? { }, ... }:
# Claude-related user services. Captured from live host on 2026-04-27 — these
# units were installed imperatively (~/.config/systemd/user/) and would be
# lost on a fresh rebuild without this declarative copy.
#
# Some depend on supporting state under ~/.claude (scripts, skills). On a
# fresh install those units fail at first tick until that scaffolding is set
# up separately.
let
  mintGhToken = import ./github-app-mint.nix { inherit pkgs; };
  brokerSockets = import ../modules/nixos/github-app-broker/sockets.nix;
  # Only a host running the broker can mint; elsewhere (dellan) there is no
  # App key to reach, so no token unit.
  brokerOnHost = osConfig.services.githubAppBroker.enable or false;

  # wait-for-github <api-url> [budget-seconds]: bounded wait until the host
  # the broker calls (services.githubAppBroker.apiUrl: api.github.com on the
  # laptop, the fake API in vm-base) accepts a TCP connection (DNS + route).
  # The 20-min calendar timer fires
  # in the same second the user manager thaws after suspend, before Wi-Fi
  # reassociates — observed 2026-11-28 at 12:29:40 and 14:00:03: every mint
  # failed, the host token aged past its 55-min limit, and the Codex sync and
  # aggregator ingest failed behind it. Same probe as aggregator-ingest's
  # (modules/nixos/aggregator-ingest-timer.nix). Always exits 0: when the
  # budget runs out the mint runs anyway and reports the real failure.
  waitForGithub = pkgs.writeShellApplication {
    name = "wait-for-github";
    runtimeInputs = [ pkgs.coreutils pkgs.bash ];
    text = ''
      url="$1"
      budget="''${2:-90}"
      # scheme://host[:port][/path] → host, port (scheme default).
      rest="''${url#*://}"
      authority="''${rest%%/*}"
      host="''${authority%%:*}"
      port="''${authority##*:}"
      if [ "$port" = "$authority" ]; then
        case "$url" in
          http://*) port=80 ;;
          *) port=443 ;;
        esac
      fi
      if ! [[ "$host" =~ ^[A-Za-z0-9.-]+$ && "$port" =~ ^[0-9]+$ ]]; then
        echo "wait-for-github: cannot parse host:port from '$url'; not waiting" >&2
        exit 0
      fi
      start=$SECONDS
      # Single quotes on purpose: host and port reach the inner bash as $1/$2,
      # never spliced into its source.
      # shellcheck disable=SC2016
      until timeout 5 bash -c ': </dev/tcp/$1/$2' _ "$host" "$port" 2>/dev/null; do
        if [ $((SECONDS - start)) -ge "$budget" ]; then
          echo "wait-for-github: $host:$port unreachable after $((SECONDS - start))s; minting anyway" >&2
          exit 0
        fi
        sleep 2
      done
      if [ $((SECONDS - start)) -gt 0 ]; then
        echo "wait-for-github: network reachable after $((SECONDS - start))s" >&2
      fi
    '';
  };
in
{
  # ReadWritePaths below must exist or the unit dies at NAMESPACE (226).
  # ~/.cache is not carried over to a fresh host, so create it here.
  # 0755 matches dellan's long-lived dir.
  #
  # host/ + scope=installation switch on mint-gh-token's host mode: a
  # whole-installation App token in host/token, read by the gh wrapper and
  # git credential helper (home/gh-host-token.nix). 0700: the token is the
  # laptop's only GitHub credential once the founder PAT is gone. `f+`
  # rewrites the marker each boot so a hand edit cannot narrow or widen it.
  #
  # host/<owner>/ holds the org installation token for each ORG_INSTALLATIONS
  # entry in ~/.config/github-app/config (multi-owner: the wrapper and helper
  # pick it for that owner's repos, home/gh-host-token.nix). Declared 0700
  # here for the klaffat org; mint-gh-token (home/github-app-mint.nix)
  # creates any other owner's dir 0700 itself.
  systemd.user.tmpfiles.rules = [
    "d %h/.cache/gh-tokens 0755 - - -"
    "d %h/.cache/gh-tokens/host 0700 - - -"
    "f+ %h/.cache/gh-tokens/host/scope 0644 - - - installation"
    "d %h/.cache/gh-tokens/host/klaffat 0700 - - -"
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
      # a long suspend leaves every gh call failing. Backoff 30s → 5min; a
      # lasting failure (broker down, App uninstalled) keeps retrying every
      # 5 min — one cheap call each — until it recovers.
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
      # Realtime, not OnUnitActiveSec: the monotonic clock stops during
      # suspend, so after a night asleep a monotonic timer would leave the
      # (60-minute) host token expired for up to its whole interval, and the
      # fail-closed gh wrapper would refuse every call meanwhile. A calendar
      # elapse that passed during suspend fires on resume.
      OnCalendar = "*:0/20";
      # No Persistent: OnBootSec already covers boot. Persistent on the old
      # monotonic timer restored last-trigger from the previous boot's stamp
      # and, if the user manager started after OnBootSec had elapsed, the
      # timer never elapsed: observed 2026-09-30, tokens went stale for 3h.
    };
    Install.WantedBy = [ "timers.target" ];
  };

  # claude-idle-handoff — proactive mission.md writer + opus-5 autofork
  # for idle Claude Code sessions. Scans every 5 min for sessions that
  # have been silent long enough to be considered "walked away from"
  # and drops a mission.md handoff so the next session can pick up
  # without replaying the whole log.
  #
  # The SCRIPT itself lives at ~/.claude/scripts/idle-handoff.sh (with
  # a helper at ~/.claude/skills/session-reflect/reflect.sh in `mission`
  # mode). Both are tracked in the ~/.claude git repo separately, NOT
  # pinned into the nix store — the script iterates hot on its own
  # cadence and putting it under nix would force a rebuild for every
  # tweak. Only the TIMER + SERVICE are declared here, so a fresh
  # rebuild re-creates the schedule; the script is (like the rest of
  # ~/.claude) provisioned by its own sync path.
  #
  # Captured from live imperative units at
  # ~/.config/systemd/user/claude-idle-handoff.{service,timer} on
  # 2026-08-08 — same rationale as the file-level comment above.
  systemd.user.services.claude-idle-handoff = {
    Unit = {
      Description = "Claude Code idle handoff — proactive mission.md write for idle sessions";
      After = [ "default.target" ];
    };
    Service = {
      Type = "oneshot";
      # %h expands to $HOME under home-manager's systemd --user.
      ExecStart = "%h/.claude/scripts/idle-handoff.sh";
      # Scanner, not real work — stay out of interactive processes' way.
      Nice = 15;
      IOSchedulingClass = "idle";
      # reflect.sh may spawn a real claude call in mission mode; 3 min
      # is comfortably above p99 and well below the 5 min timer cadence
      # so a stuck run cannot pile up two invocations.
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

  # claude-pull — the ONLY writer to ~/.claude, as of 2026-08-31.
  #
  # It began as the pull half of a push/pull pair: sync-agent.sh (cron,
  # 13:47) auto-committed and pushed, but nothing brought origin's
  # commits back down, so a PR merged in the GitHub UI never reached the
  # checkout that actually runs the config — skills, hooks and settings
  # sat at the last local commit until someone pulled by hand.
  #
  # The push half is now gone (see the crontab block in
  # home/jonathan-linux.nix for why). ~/.claude is read-only: work
  # happens in worktrees under ~/worktrees/claude-<slug> and reaches
  # master through a PR, and this timer is what brings it back down.
  # That makes fast-forward-only a load-bearing property rather than a
  # nicety — nothing local should ever diverge for it to reconcile.
  #
  # Same split as claude-idle-handoff above: the TIMER and SERVICE are
  # declared here so a fresh rebuild re-creates the schedule, while the
  # script lives in the ~/.claude repo (it iterates on that repo's own
  # cadence and pinning it into the store would force a rebuild per
  # tweak). The script is fast-forward-only by construction — unlike
  # /etc/nixos, ~/.claude is a live working tree that sessions write to,
  # so nixos-deploy's `git reset --hard` would destroy in-flight work.
  # RETIRED 2026-10-27, and deliberately not replaced by a user unit.
  #
  # The service and timer that used to live here pulled claude-config into
  # ~/Repos/claude-config, which was also the tree ~/.claude was SERVED from.
  # That coupling is the thing Jonathan objected to: "Repos/claude-config is
  # the dev version, and .claude is the deployed artefact. Real weird for
  # production to depend on dev." The serving tree now lives at
  # /var/lib/claude-runtime/checkout, written only by
  # claude-runtime-deploy.service running as the claude-deploy system user —
  # see modules/nixos/claude-runtime-deploy.nix, which carries the full
  # reasoning, including why it is not root and why its ExecStart is
  # store-pinned rather than %h-relative.
  #
  # Two consequences worth stating plainly, because neither is a regression:
  #
  #   * ~/Repos/claude-config no longer auto-updates. It is a DEV checkout:
  #     branches, worktrees and rebases live there, and an unattended
  #     fast-forward of a tree someone may be mid-rebase on is not a service.
  #     Pull it by hand, or cut a worktree from origin/master as the policy
  #     already requires.
  #   * the whole "TEMPORARILY NOT ENABLED" hold that used to sit on this
  #     timer is gone with it. That hold existed because a pull would relocate
  #     files out from under ~50 registered hook paths in the LIVE ~/.claude
  #     before any mount existed. The deploy unit cannot do that: it only ever
  #     writes its own clone, which nothing reads until the cutover marker is
  #     created, so it is enabled from the start — and in fact must run before
  #     the marker, since the clone has to exist for the mounts to have a
  #     source.
  #
  # The sibling pullers below (claude-marketplace-pull, klaffat-pull) stay as
  # user units: they target OTHER repositories that are not served through the
  # projection, and %h is correct for a unit whose service manager is the
  # user's own.

  # claude-marketplace-pull — the same puller, second target.
  #
  # ~/.claude/plugins/marketplaces/jonathanmoregard is an INDEPENDENT nested
  # git checkout: `plugins/` is gitignored in ~/.claude, so claude-pull above
  # never touched it however often it ran. It is also the tree the harness
  # actually resolves plugins from, which makes it going stale worse than
  # ~/.claude going stale — measured 2026-08-31 at 35 commits behind origin,
  # meaning every session in that window served skills, commands and agents
  # from an old tree while reporting success. Merged plugin work simply never
  # reached the running harness.
  #
  # A SIBLING UNIT, not a loop inside claude-pull.sh. The script is
  # `set -euo pipefail` and exits 1 on any state it will not resolve by force,
  # so a single unit iterating over both repos would let one target's problem
  # abort the other's pull — and systemd could no longer say which repo is red,
  # nor could `journalctl --user -u <unit>` separate them. Two units, two
  # failure domains, one implementation of the careful part: bounded fetch,
  # fast-forward-only, the lock shared with sync-agent.sh, alert debounce.
  # CLAUDE_PULL_REPO is the seam the script already exposes for exactly this.
  #
  # Fast-forward-only is load-bearing here for a reason ~/.claude does not
  # have: this clone deliberately carries a local dev overlay (an untracked
  # symlink to a live superpowers checkout). `git pull --ff-only` refuses when
  # local work is in the way and changes nothing, which is the correct outcome
  # — the overlay outranks an automated update. That refusal is REPORTED, never
  # forced: never a reset, never a stash. The report reaches a Claude session
  # through hooks/claude-pull-health.py in the ~/.claude repo, which reads the
  # status records this script writes; a desktop toast alone would leave every
  # session blind to it, which is the failure this whole pair of changes ends.
  systemd.user.services.claude-marketplace-pull = {
    Unit = {
      Description = "Fast-forward the Claude plugin marketplace clone to origin";
      After = [ "default.target" ];
    };
    Service = {
      Type = "oneshot";
      # %h expands to $HOME under home-manager's systemd --user.
      ExecStart = "%h/.claude/scripts/claude-pull.sh";
      # ABSOLUTE path, interpolated at build time, NOT "%h/...". systemd
      # expands specifiers in ExecStart= but NOT in Environment=. Measured on
      # this host before writing this line:
      #
      #   $ systemd-run --user --wait --pipe -p 'Environment=PROBE=%h/marker' \
      #         /bin/sh -c 'echo "EXPANDED: $PROBE"'
      #   EXPANDED: %h/marker
      #
      # Copying the ExecStart spelling here would hand the script a relative
      # path literally named "%h", it would pull a directory that does not
      # exist, and the marketplace clone would keep silently rotting — the
      # exact failure this unit exists to end, reintroduced by a specifier that
      # looks right. tests/base.nix asserts the absolute path AND the absence
      # of any surviving "%h" in this unit's environment block.
      Environment = [
        "CLAUDE_PULL_REPO=${config.home.homeDirectory}/.claude/plugins/marketplaces/jonathanmoregard"
      ];
      # Background maintenance — never compete with an interactive session.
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
      # Same cadence as claude-pull and the same reason for OnCalendar over
      # OnUnitActiveSec (Persistent= only applies to calendar timers, and this
      # is a laptop that suspends). Offset five minutes so the two pullers do
      # not fetch GitHub in the same breath on every tick — they share no lock,
      # being different repos, so the stagger is about network and wakeups
      # rather than correctness.
      OnCalendar = "*:5/10";
      Persistent = true;
      AccuracySec = "1min";
      RandomizedDelaySec = "1min";
      Unit = "claude-marketplace-pull.service";
    };
    Install.WantedBy = [ "timers.target" ];
  };

  # klaffat-pull — keep the non-development Klaffat checkout on clean,
  # current main. Feature work happens in dedicated worktrees; requiring the
  # expected branch and a clean tree makes this unattended pull fail closed
  # instead of reconciling or overwriting local work.
  systemd.user.services.klaffat-pull = {
    Unit = {
      Description = "Fast-forward the clean Klaffat main checkout to origin";
      After = [ "default.target" ];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "%h/.claude/scripts/claude-pull.sh";
      # Environment= does not expand systemd specifiers, so interpolate the
      # absolute repository path at build time.
      Environment = [
        "CLAUDE_PULL_REPO=${config.home.homeDirectory}/Repos/klaffat"
        "CLAUDE_PULL_EXPECT_BRANCH=main"
        "CLAUDE_PULL_EXPECT_UPSTREAM=origin/main"
        "CLAUDE_PULL_REQUIRE_CLEAN=1"
        "CLAUDE_PULL_UNIT=klaffat-pull"
      ];
      Nice = 10;
      IOSchedulingClass = "idle";
      TimeoutStartSec = 180;
    };
  };

  systemd.user.timers.klaffat-pull = {
    Unit.Description = "Poll origin for Klaffat main every 30 minutes";
    Timer = {
      OnCalendar = "*:2/30";
      Persistent = true;
      AccuracySec = "1min";
      RandomizedDelaySec = "1min";
      Unit = "klaffat-pull.service";
    };
    Install.WantedBy = [ "timers.target" ];
  };

  # claude-proposals-push — the same split as the two pullers above, pointed
  # the other way.
  #
  # ~/.local/state/claude-proposals is the RSI proposals sink. The nightly
  # reviewer writes into it at 03:20 (rsiDailyReview in home/jonathan-linux.nix),
  # the intake gate annotates every file in it, and /review-improvements edits
  # it. Until 2026-09-03 it had no git remote at all, so every proposal this
  # machine has ever generated lived on exactly one disk — the sink was moved
  # OUT of ~/.claude precisely so it would stop dirtying the config repo, and
  # the side effect was that it stopped being pushed anywhere with it.
  #
  # It now has a private GitHub origin, and nothing was pushing it unattended:
  # rsi-daily-review only writes files, and push-proposals.sh only runs when a
  # human runs /review-improvements. This timer is that missing half.
  #
  # WHY THE SCRIPT DOES THE CAREFUL PART. It commits whatever the sink holds —
  # correct HERE and wrong for ~/.claude, whose auto-committer was deleted on
  # purpose (see the crontab block in home/jonathan-linux.nix): ~/.claude's
  # working tree IS the running configuration, while the sink is a store nothing
  # reads to decide behaviour. It runs gitleaks and fails CLOSED before every
  # push, because proposals are generated by a model reading session transcripts
  # and can quote a credential that was on screen. It takes the intake gate's
  # own lock so a tick cannot commit a half-annotated proposal. And it never
  # forces, rebases or resets — a diverged remote is reported and left alone.
  # All of that is exercised by tests/test_claude_proposals_push.sh in the
  # ~/.claude repo; tests/base.nix covers what belongs to the unit.
  #
  # GITLEAKS= IS NOT DECORATION. The script refuses to push when it cannot
  # scan, so a unit that cannot find gitleaks is a unit that silently never
  # pushes. A systemd user unit does not inherit the login shell's PATH, and
  # gitleaks lives in the per-user nix profile rather than in
  # /run/current-system/sw/bin, so the store path is pinned here at build time
  # rather than left to `command -v`. It is an absolute path for the reason
  # claude-marketplace-pull.service documents two units up: systemd expands
  # specifiers in ExecStart= but NOT in Environment=.
  systemd.user.services.claude-proposals-push = {
    Unit = {
      Description = "Commit, secret-scan and push the RSI proposals sink to its private remote";
      After = [ "default.target" ];
    };
    Service = {
      Type = "oneshot";
      # %h expands to $HOME under home-manager's systemd --user.
      ExecStart = "%h/.claude/scripts/claude-proposals-push.sh";
      Environment = [ "GITLEAKS=${pkgs.gitleaks}/bin/gitleaks" ];
      # Background maintenance — never compete with an interactive session.
      Nice = 10;
      IOSchedulingClass = "idle";
      # The script bounds each of its own steps (30s for the intake lock, 60s
      # fetch, 120s push); this is the backstop for a hang anywhere else, and
      # sits well under the 15-minute cadence so a wedged tick cannot overlap
      # the next one.
      TimeoutStartSec = 300;
    };
  };

  systemd.user.timers.claude-proposals-push = {
    Unit.Description = "Push the RSI proposals sink to its private remote every 15 minutes";
    Timer = {
      # Calendar rather than monotonic for the same reason as the pullers —
      # Persistent= has no effect on OnUnitActiveSec= — and it matters more
      # here: the reviewer writes at 03:20 and this is a laptop that is
      # reliably asleep at 03:20. Without catch-up the night's proposals would
      # wait for whenever the machine next happens to be awake on a boundary.
      #
      # :07/:22/:37/:52 — a third offset, distinct from claude-pull (:0/10) and
      # claude-marketplace-pull (:5/10), so the three do not reach GitHub in
      # the same breath. Fifteen minutes rather than ten because a backup does
      # not need ten-minute freshness and each tick costs a network round trip.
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
