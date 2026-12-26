# claude-egress-observe: log, never block, the new outbound connections of
# interactive Claude Code sessions, matched by cgroup (claude-egress.slice):
# Claude Code shares uid 1000 with the browser, so `meta skuid` cannot tell
# them apart. Blocking needs an allowlist built from this data first, since an
# unlisted destination under `drop` hangs to the client's timeout.
# Test: nix build .#checks.x86_64-linux.vm-claude-egress
#
# `socket cgroupv2` takes a path relative to /sys/fs/cgroup and resolves it to
# an inode when the rule is parsed: a ruleset naming a missing cgroup fails to
# load, and a recreated slice silently matches nothing. So the table loads
# without the rule, and claude-egress-bind adds it at runtime and re-checks it
# on a timer. `level N` matches the ancestor at depth N, so everything below
# the slice matches, MCP servers included.
#
# nft `log` is rate-limited printk and can drop lines in a burst: the report is
# a lower bound on the destinations.
#
# A standalone `inet claude_egress` table beside the iptables backend; it never
# touches networking.firewall or enables networking.nftables (asserted), since
# switching the backend on a host running docker, libvirt and tailscale is a
# risk this module does not take.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.claudeEgressObserve;

  tableName = "claude_egress";
  chainName = "output";
  logPrefix = "claude-egress: ";
  sliceUnit = "claude-egress.slice";
  stateDir = "/run/claude-egress";
  # /var/lib, not /run: the resolution snapshot is only worth having if it
  # survives the reboot between an observation and the report that reads it.
  libDir = "/var/lib/claude-egress";

  # Holds no cgroup match: a missing cgroup would fail the load. The bare `table`
  # line makes the delete unable to fail, and the delete makes a restart start
  # from a clean chain.
  baseRulesetText = ''
    table inet ${tableName}
    delete table inet ${tableName}

    table inet ${tableName} {
      chain ${chainName} {
        type filter hook output priority 0; policy accept;
      }
    }
  '';

  baseRuleset = pkgs.writeText "claude-egress-base.nft" baseRulesetText;

  # Its own string so the assertion below can check it for `drop`.
  ruleVerdict = ''ct state new counter log prefix "${logPrefix}"'';

  bindScript = pkgs.writeShellApplication {
    name = "claude-egress-bind";
    runtimeInputs = with pkgs; [ nftables coreutils findutils gnugrep ];
    text = import ../../lib/script.nix ./claude-egress-bind.sh {
      stateDir = stateDir;
      sliceUnit = sliceUnit;
      tableName = tableName;
      chainName = chainName;
      ruleVerdict = ruleVerdict;
    };
  };

  candidateArray = ''
    candidates=(
    ${lib.concatMapStrings (h: "  ${lib.escapeShellArg h}\n") cfg.candidateHosts}
    )'';

  # Candidate hosts sit behind CDNs with short TTLs, so an address observed days
  # ago may no longer resolve to its name and would be filed as unmatched. A
  # timer snapshots the forward resolution near the observation; the reporter
  # unions it with a fresh one. Rows expire after resolutionTtlDays in both
  # writer and reader, since a recycled address would vouch for a new occupant.
  resolveScript = pkgs.writeShellApplication {
    name = "claude-egress-resolve";
    runtimeInputs = with pkgs; [ coreutils gawk getent ];
    text = ''
      ${candidateArray}

      lib_dir="${libDir}"
      table="$lib_dir/resolutions.tsv"
      mkdir -p "$lib_dir"

      tmp="$(mktemp)"
      # shellcheck disable=SC2064
      trap "rm -f '$tmp'" EXIT

      # Third column: when the pair was seen, so rows can expire.
      now="$(date +%s)"
      cutoff=$(( now - ${toString cfg.resolutionTtlDays} * 86400 ))

      for host in "''${candidates[@]}"; do
        while IFS= read -r ip; do
          [ -n "$ip" ] || continue
          printf '%s\t%s\t%s\n' "$ip" "$host" "$now"
        done < <(getent ahosts "$host" 2>/dev/null | awk '/STREAM/{print $1}' | sort -u)
      done > "$tmp"

      new_count="$(wc -l < "$tmp")"
      old_count=0
      if [ -r "$table" ]; then
        old_count="$(wc -l < "$table")"
      fi

      # Newest first, aged out, deduplicated on the ip/name pair (the whole line
      # carries a timestamp), then capped so a rotating CDN cannot grow the file
      # without bound. A missing or non-numeric timestamp reads as 0 and is dropped.
      # One awk over both files, not cat | awk | head: under pipefail, head closing
      # early turns the pipeline into exit 141 once the table exceeds the cap.
      touch "$table"
      awk -F'\t' -v max=${toString cfg.resolutionTableMaxEntries} -v cutoff="$cutoff" \
        '$3 + 0 >= cutoff && !seen[$1 FS $2]++ { print; if (++n >= max) exit }' \
        "$tmp" "$table" > "$table.new"
      mv "$table.new" "$table"
      chmod 0644 "$table"
      date -Is > "$lib_dir/resolved-at"
      chmod 0644 "$lib_dir/resolved-at"

      retained="$(wc -l < "$table")"
      echo "claude-egress-resolve: $new_count address/name pairs this pass, $retained retained of $((old_count + new_count)) seen (TTL ${toString cfg.resolutionTtlDays}d)"
    '';
  };

  reportScript = pkgs.writeShellApplication {
    name = "claude-egress-report";
    runtimeInputs = with pkgs; [
      coreutils gnugrep gnused gawk systemd getent findutils nftables
    ];
    text = ''
      since="''${1:--7 days}"
      state_dir="${stateDir}"
      lib_dir="${libDir}"

      ${candidateArray}

      echo "claude-egress-report — window: $since"
      echo

      # nft log lines are printk records, in the kernel journal. `_TRANSPORT=kernel`,
      # not `-k`, which implies -b and silently cuts the window at the last boot.
      observed="$(journalctl _TRANSPORT=kernel --no-pager --since "$since" 2>/dev/null \
        | grep -F ${lib.escapeShellArg logPrefix} \
        | sed -n 's/.*DST=\([0-9a-fA-F.:]*\).*DPT=\([0-9]*\).*/\1 \2/p' \
        | sort | uniq -c | sort -rn || true)"

      # Reverse DNS cannot name CDN addresses and MagicDNS hides names, so join on a
      # forward resolution of the candidate list from this host and resolver.
      declare -A names=()

      remember() {
        case " ''${names[$1]:-} " in
          *" $2 "*) ;;
          *) names[$1]="''${names[$1]:-}''${names[$1]:+ }$2" ;;
        esac
      }

      # The snapshot first: it holds answers from when the traffic was seen. Expired
      # rows are skipped here too, since the roll may not have run.
      snap_used=0
      snap_expired=0
      ttl_cutoff=$(( $(date +%s) - ${toString cfg.resolutionTtlDays} * 86400 ))
      if [ -r "$lib_dir/resolutions.tsv" ]; then
        while IFS=$'\t' read -r ip host ts; do
          [ -n "$ip" ] && [ -n "$host" ] || continue
          # A row that cannot prove its age counts as expired; over-reporting section 2
          # is the safe direction.
          case "''${ts:-}" in
            ""|*[!0-9]*) snap_expired=$((snap_expired + 1)); continue ;;
          esac
          if [ "$ts" -lt "$ttl_cutoff" ]; then
            snap_expired=$((snap_expired + 1))
            continue
          fi
          snap_used=$((snap_used + 1))
          remember "$ip" "$host"
        done < "$lib_dir/resolutions.tsv"
      fi

      # Then a live resolution, so the report is useful before the timer
      # has ever run and picks up anything that moved since.
      for host in "''${candidates[@]}"; do
        while IFS= read -r ip; do
          [ -n "$ip" ] && remember "$ip" "$host"
        done < <(getent ahosts "$host" 2>/dev/null | awk '/STREAM/{print $1}' | sort -u)
      done

      matched=""
      unmatched=""
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        count="$(printf '%s' "$line" | awk '{print $1}')"
        ip="$(printf '%s' "$line" | awk '{print $2}')"
        port="$(printf '%s' "$line" | awk '{print $3}')"
        if [ -n "''${names[$ip]:-}" ]; then
          matched="$matched$(printf '  %-6s %-39s %-5s %s' "$count" "$ip" "$port" "''${names[$ip]}")"$'\n'
        else
          unmatched="$unmatched$(printf '  %-6s %-39s %-5s' "$count" "$ip" "$port")"$'\n'
        fi
      done <<< "$observed"

      echo "== 1. matched (candidate phase-2 allowlist entries) =="
      if [ -n "$matched" ]; then
        printf '  %-6s %-39s %-5s %s\n' COUNT ADDRESS PORT NAMES
        printf '%s' "$matched"
      else
        echo "  (none)"
      fi
      echo

      echo "== 2. unmatched (needs manual attention) =="
      if [ -n "$unmatched" ]; then
        printf '  %-6s %-39s %-5s\n' COUNT ADDRESS PORT
        printf '%s' "$unmatched"
      else
        echo "  (none)"
      fi
      echo

      echo "== 3. health =="
      if [ ! -r "$state_dir/state" ]; then
        echo "  UNKNOWN: no $state_dir/state — has claude-egress-bind.service ever run?"
      else
        # shellcheck disable=SC1091
        state=""; path=""; level=""; inode=""; checked_at=""
        while IFS='=' read -r k v; do
          case "$k" in
            state) state="$v" ;;
            path) path="$v" ;;
            level) level="$v" ;;
            inode) inode="$v" ;;
            checked_at) checked_at="$v" ;;
          esac
        done < "$state_dir/state"

        echo "  recorded state:  $state"
        [ -n "$path" ] && echo "  bound cgroup:    $path (level $level, inode $inode)"
        echo "  last checked:    $checked_at"
        if [ -r "$state_dir/bound-at" ]; then
          echo "  last (re)bound:  $(cat "$state_dir/bound-at")"
        else
          echo "  last (re)bound:  never"
        fi

        # Cross-check against the live filesystem rather than trusting the
        # record: a bind unit that died between ticks leaves a state file
        # that still says "bound".
        if [ -n "$path" ] && [ -d "/sys/fs/cgroup/$path" ]; then
          live_ino="$(stat -c %i "/sys/fs/cgroup/$path")"
          if [ "$live_ino" = "$inode" ]; then
            echo "  live check:      OK — recorded inode matches the live cgroup"
          else
            echo "  live check:      STALE — cgroup was recreated (live inode $live_ino != recorded $inode)"
            echo "                   the rule currently matches NOTHING; run claude-egress-bind.service"
          fi
        elif [ "$state" = absent ]; then
          echo "  live check:      slice not started — nothing is being observed"
        else
          echo "  live check:      STALE — recorded cgroup path no longer exists"
        fi

        # `systemctl is-active` prints the state and exits non-zero for any state but
        # active, so `|| echo unknown` would add a second line.
        timer_state="$(systemctl is-active claude-egress-bind.timer 2>/dev/null || true)"
        table_state="$(systemctl is-active claude-egress-table.service 2>/dev/null || true)"
        echo "  bind timer:      ''${timer_state:-unknown}"
        echo "  table unit:      ''${table_state:-unknown}"
      fi

      if [ -r "$lib_dir/resolutions.tsv" ]; then
        echo "  resolution snapshot: $(wc -l < "$lib_dir/resolutions.tsv") pairs, last refreshed $(cat "$lib_dir/resolved-at" 2>/dev/null || echo never)"
        echo "                       $snap_used within the ${toString cfg.resolutionTtlDays}-day TTL, $snap_expired aged out and ignored"
      else
        echo "  resolution snapshot: MISSING — section 2 will over-report until claude-egress-resolve.service has run"
      fi

      # How much of the window the journal can answer for: "no unknown destinations"
      # versus "no records". `awk NR==1` without exit, not `head -1`: an early-exiting
      # reader SIGPIPEs journalctl into exit 141 under pipefail.
      oldest_kernel="$(journalctl _TRANSPORT=kernel --no-pager -o short-iso \
        --since "$since" 2>/dev/null | awk 'NR == 1 { print $1 }' || true)"
      echo "  kernel journal:  oldest record in window ''${oldest_kernel:-(none readable)}"

      if rules="$(nft list chain inet ${tableName} ${chainName} 2>/dev/null)"; then
        echo "  live rule:"
        printf '%s\n' "$rules" | sed -n 's/^/    /p'
      else
        echo "  live rule:       (not readable as this user — re-run with sudo to see it)"
      fi
    '';
  };
in
{
  options.services.claudeEgressObserve = {
    enable = lib.mkEnableOption "Claude Code egress observation (phase 1: log only)";

    user = lib.mkOption {
      type = lib.types.str;
      default = "jonathan";
      description = "User whose claude-egress.slice cgroup is observed.";
    };

    resolutionTableMaxEntries = lib.mkOption {
      type = lib.types.ints.positive;
      default = 20000;
      description = ''
        Cap on retained address/name pairs in the rolling resolution
        snapshot. Newest entries are kept; CDN address rotation would
        otherwise grow the file without bound.
      '';
    };

    resolutionTtlDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = ''
        How long an address/name pair in the rolling resolution snapshot
        is allowed to keep vouching for an address. Cloud and CDN
        addresses are recycled between operators, so a pair with no expiry
        eventually joins a genuinely unknown destination back to a name it
        no longer has — and the report files it as matched instead of
        surfacing it. Must exceed the widest window passed to
        claude-egress-report (default -7 days), or observations at the far
        end of that window come back nameless.
      '';
    };

    candidateHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      description = ''
        Hostnames the reporter resolves FORWARD, from this host, to turn
        observed destination addresses into names. Not an allowlist — it
        is only a join table, and adding a name here grants nothing.
      '';
      default = [
        # Claude Code itself
        "api.anthropic.com"
        "console.anthropic.com"
        "statsig.anthropic.com"
        "claude.ai"
        # npm / node — the native installer self-updates
        "registry.npmjs.org"
        # git remotes used by the session and its skills
        "github.com"
        "api.github.com"
        "codeload.github.com"
        "raw.githubusercontent.com"
        "objects.githubusercontent.com"
        # MCP: research-agent
        "api.exa.ai"
        "mcp.exa.ai"
        "api.tavily.com"
        "mcp.tavily.com"
        # MCP: injection scanner used by the research-agent wrappers
        "api.lakera.ai"
        # Model Armor
        "modelarmor.europe-west4.rep.googleapis.com"
        # MCP: reddit
        "www.reddit.com"
        "oauth.reddit.com"
        # Google OAuth token exchange for Model Armor
        "oauth2.googleapis.com"
        "www.googleapis.com"
        # MCP: ticktick / calendly (aggregator + chief-of-staff surfaces)
        "api.ticktick.com"
        "ticktick.com"
        # the direct ticktick http MCP server (claude-mcp-servers.nix)
        "mcp.ticktick.com"
        "api.calendly.com"
        # nix substituters — a rebuild started from inside a session
        "cache.nixos.org"
        "jonathanmoregard.cachix.org"
      ];
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !config.networking.nftables.enable;
        message = ''
          services.claudeEgressObserve loads a standalone `inet claude_egress`
          table alongside the running iptables backend. It must not be combined
          with networking.nftables.enable — see the module header.
        '';
      }
      {
        assertion =
          !(lib.hasInfix "drop" baseRulesetText) && !(lib.hasInfix "drop" ruleVerdict);
        message = ''
          services.claudeEgressObserve is phase 1 and must LOG, never block.
          A blocking verdict belongs in the separate phase-2 change, built on
          the allowlist this phase's data produces.
        '';
      }
    ];

    # Without linger, user@<uid>.service is destroyed at logout and every cgroup
    # inode beneath it changes. mkDefault: nixos-auto-deploy.nix lingers its notify
    # user too.
    users.users.${cfg.user}.linger = lib.mkDefault true;

    environment.systemPackages = [ reportScript ];

    systemd.services.claude-egress-table = {
      description = "Load the claude_egress nftables table (no cgroup rule)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-pre.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.nftables}/bin/nft -f ${baseRuleset}";
        # `-` so stopping a unit whose table is already gone is not a
        # failure.
        ExecStop = "-${pkgs.nftables}/bin/nft delete table inet ${tableName}";
      };
    };

    systemd.services.claude-egress-bind = {
      description = "Bind the claude_egress log rule to ${sliceUnit}'s live cgroup";
      # Wanted by the table service, so reloading the table pulls the rule back in.
      wantedBy = [ "multi-user.target" "claude-egress-table.service" ];
      after = [ "claude-egress-table.service" ];
      requires = [ "claude-egress-table.service" ];
      # Restarting the table empties the chain, so this restarts in the same
      # transaction instead of waiting for the next tick.
      partOf = [ "claude-egress-table.service" ];
      environment.CLAUDE_EGRESS_USER = cfg.user;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${bindScript}/bin/claude-egress-bind";
      };
    };

    systemd.services.claude-egress-resolve = {
      description = "Snapshot forward DNS for the claude-egress candidate hosts";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${resolveScript}/bin/claude-egress-resolve";
        StateDirectory = "claude-egress";
        # A resolver that hangs must not wedge the unit indefinitely; a
        # missed snapshot is recoverable, a stuck one is not.
        TimeoutStartSec = "5min";
      };
    };

    systemd.timers.claude-egress-resolve = {
      description = "Refresh the claude-egress forward-resolution snapshot";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        # Calendar, not monotonic: it catches up after suspend, and Persistent=
        # (calendar timers only) catches up on time powered off.
        OnCalendar = "*:0/30";
        Persistent = true;
        AccuracySec = "1min";
        Unit = "claude-egress-resolve.service";
      };
    };

    systemd.timers.claude-egress-bind = {
      description = "Re-check the claude_egress cgroup binding";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        # 1min after boot: the user manager and the slice need to exist
        # first, and an absent slice is a no-op anyway.
        OnBootSec = "1min";
        OnUnitActiveSec = "5min";
        AccuracySec = "30s";
        Unit = "claude-egress-bind.service";
      };
    };
  };
}
