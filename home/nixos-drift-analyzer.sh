      set -euo pipefail

      nix_env_bin="${NIXOS_DRIFT_NIX_ENV_BIN:-@nix@/bin/nix-env}"
      deployed_config="${NIXOS_DRIFT_DEPLOYED_CONFIG:-/etc/nixos}"
      anchor="${NIXOS_DRIFT_ANCHOR:-$HOME/Repos/nixos-config-worktrees/main}"
      xdg_state="${XDG_STATE_HOME:-$HOME/.local/state}"
      xdg_config="${XDG_CONFIG_HOME:-$HOME/.config}"
      vscodium_tool="${NIXOS_DRIFT_VSCODIUM_TOOL:-@vscodiumDriftTool@/bin/vscodium-drift-tool}"
      vscodium_settings="${NIXOS_DRIFT_VSCODIUM_SETTINGS:-$xdg_config/VSCodium/User/settings.json}"
      vscodium_state="${NIXOS_DRIFT_VSCODIUM_STATE:-$xdg_state/vscodium-drift}"
      vscodium_declared="${NIXOS_DRIFT_VSCODIUM_DECLARED:-$vscodium_state/declared.json}"
      report_dir="${XDG_DATA_HOME:-$HOME/.local/share}/nixos-drift-analyzer"
      state_dir="$xdg_state/nixos-drift-analyzer"
      latest="$report_dir/latest.md"
      last_success="$state_dir/last-success"

      mkdir -p "$report_dir" "$state_dir"
      scratch=$(mktemp -d "$state_dir/.run.XXXXXX")
      report_tmp=$(mktemp "$report_dir/.latest.md.XXXXXX")
      success_tmp=$(mktemp "$state_dir/.last-success.XXXXXX")
      cleanup() {
        rm -rf "$scratch"
        rm -f "$report_tmp" "$success_tmp"
      }
      trap cleanup EXIT

      findings="$scratch/findings"
      : > "$findings"
      finding_count=0
      add_finding() {
        heading=$1
        details=$2
        finding_count=$((finding_count + 1))
        {
          printf '## %s\n\n' "$heading"
          printf '~~~text\n%s\n~~~\n\n' "$details"
        } >> "$findings"
      }

      # A failed probe is an analyzer failure, not a clean bill of health.
      # Keep last successful report and heartbeat untouched in that case.
      set +e
      imperative=$("$nix_env_bin" --query 2> "$scratch/nix-env.err")
      probe_status=$?
      set -e
      if [ "$probe_status" -ne 0 ]; then
        cat "$scratch/nix-env.err" >&2
        exit "$probe_status"
      fi
      if [ -n "$imperative" ]; then
        add_finding "Imperative nix-env packages" "$imperative"
      fi

      local_bin="$HOME/.local/bin"
      if [ -d "$local_bin" ]; then
        : > "$scratch/local-bin"
        find "$local_bin" -mindepth 1 -maxdepth 1 -print0 \
          | sort -z > "$scratch/local-bin-entries"
        while IFS= read -r -d $'\0' entry; do
          resolved=$(readlink -f "$entry" 2>/dev/null || printf '%s' "$entry")
          name=${entry#"$local_bin"/}
          case "$resolved" in
            /nix/store/*) ;;
            # Claude Code's self-updating native installer belongs here
            # (home/claude-egress-slice.nix). Only that exact shape is exempt,
            # so a hand-copied `claude` still reports.
            "$HOME"/.local/share/claude/versions/*)
              [ "$name" = claude ] \
                || printf '%s\n' "$name" >> "$scratch/local-bin" ;;
            # Same for Wispr Flow's installer, which links its self-updating
            # AppImage here (CLAUDE.md, "Known gaps / manual steps").
            "$HOME"/.local/share/wispr-flow/WisprFlow.AppImage)
              [ "$name" = wispr-flow ] \
                || printf '%s\n' "$name" >> "$scratch/local-bin" ;;
            *) printf '%s\n' "$name" >> "$scratch/local-bin" ;;
          esac
        done < "$scratch/local-bin-entries"
        if [ -s "$scratch/local-bin" ]; then
          add_finding \
            "Entries outside /nix/store in ~/.local/bin" \
            "$(cat "$scratch/local-bin")"
        fi
      fi

      # Home-manager links every user unit, drop-in and *.wants entry straight into
      # /nix/store; anything else was put there imperatively. The immediate link
      # target is checked, not the resolved one: an imperative enable of a declared
      # unit resolves into the store through the unit's own link.
      user_units="${NIXOS_DRIFT_SYSTEMD_USER_DIR:-$HOME/.config/systemd/user}"
      if [ -d "$user_units" ]; then
        : > "$scratch/user-units"
        find "$user_units" -mindepth 1 ! -type d -print0 \
          | sort -z > "$scratch/user-unit-entries"
        while IFS= read -r -d $'\0' entry; do
          target=$(readlink "$entry" 2>/dev/null || true)
          case "$target" in
            /nix/store/*) ;;
            *) printf '%s\n' "${entry#"$user_units"/}" >> "$scratch/user-units" ;;
          esac
        done < "$scratch/user-unit-entries"
        if [ -s "$scratch/user-units" ]; then
          add_finding \
            "Unmanaged entries in ~/.config/systemd/user" \
            "$(cat "$scratch/user-units")"
        fi
      fi

      if git -c safe.directory="$deployed_config" -C "$deployed_config" \
        rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        set +e
        deployed_status=$(git -c safe.directory="$deployed_config" \
          -C "$deployed_config" status --porcelain --untracked-files=all \
          2> "$scratch/deployed-git.err")
        probe_status=$?
        set -e
        if [ "$probe_status" -ne 0 ]; then
          cat "$scratch/deployed-git.err" >&2
          exit "$probe_status"
        fi
        if [ -n "$deployed_status" ]; then
          add_finding "Deployed NixOS checkout has changes" "$deployed_status"
        fi
      else
        add_finding \
          "Deployed NixOS checkout is not a Git worktree" \
          "$deployed_config"
      fi

      if git -c safe.directory="$anchor" -C "$anchor" \
        rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        set +e
        git -c safe.directory="$anchor" -C "$anchor" worktree list --porcelain \
          > "$scratch/worktrees" 2> "$scratch/worktrees.err"
        probe_status=$?
        set -e
        if [ "$probe_status" -ne 0 ]; then
          cat "$scratch/worktrees.err" >&2
          exit "$probe_status"
        fi
        main_worktrees=$(grep -c '^branch refs/heads/main$' "$scratch/worktrees" || true)
        if [ "$main_worktrees" -gt 1 ]; then
          main_paths=$(awk '
            /^worktree / { path = substr($0, 10) }
            /^branch refs\/heads\/main$/ { print path }
          ' "$scratch/worktrees")
          add_finding \
            "Multiple worktrees share refs/heads/main" \
            "$main_paths"
        fi
      else
        add_finding "NixOS config anchor is unavailable" "$anchor"
      fi

      # The Codium Claude config directory (home/claude-codium-config.nix) is
      # writable, so a skill written straight into it survives deploys until a fresh
      # install drops it. Managed entries link into the store or ~/.claude/skills;
      # the immediate target is checked, as for systemd/user.
      codium_dir="${NIXOS_DRIFT_CODIUM_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/claude-codium}"
      codium_seed="${NIXOS_DRIFT_CODIUM_SEED:-@codiumLocalSeed@}"
      codium_shared="${NIXOS_DRIFT_CODIUM_SHARED:-$HOME/.claude/skills}"
      if [ -d "$codium_dir/skills" ]; then
        : > "$scratch/codium-skills"
        : > "$scratch/codium-shadow"
        find "$codium_dir/skills" -mindepth 1 -maxdepth 1 -print0 \
          | sort -z > "$scratch/codium-entries"
        while IFS= read -r -d $'\0' entry; do
          name=${entry#"$codium_dir"/skills/}
          target=$(readlink "$entry" 2>/dev/null || true)
          case "$target" in
            /nix/store/*) continue ;;
            "$codium_shared"/*) continue ;;
          esac
          printf '%s\n' "$name" >> "$scratch/codium-skills"
          # A live skill named like a shared one wins silently: activation
          # leaves a real directory alone instead of relinking over it.
          if [ -e "$codium_shared/$name" ]; then
            printf '%s\n' "$name" >> "$scratch/codium-shadow"
          fi
        done < "$scratch/codium-entries"
        if [ -s "$scratch/codium-skills" ]; then
          add_finding \
            "Codium-only skills live but not declared" \
            "$(cat "$scratch/codium-skills")"
        fi
        if [ -s "$scratch/codium-shadow" ]; then
          add_finding \
            "Codium skills shadowing a shared skill of the same name" \
            "$(cat "$scratch/codium-shadow")"
        fi
      fi

      # local.md is seeded once and the user's from then on; byte-identical to
      # the seed means nothing was written there yet.
      if [ -f "$codium_dir/local.md" ] && [ -f "$codium_seed" ] \
        && ! cmp -s "$codium_dir/local.md" "$codium_seed"; then
        add_finding \
          "Codium session notes live but not declared" \
          "$codium_dir/local.md"
      fi

      # VSCodium's settings.json is writable too (home/vscodium.nix): undeclared live
      # keys and keys the activation merge overrode are both findings, which the tool
      # formats.
      if [ -f "$vscodium_declared" ] || [ -d "$vscodium_state" ]; then
        vscodium_count=$("$vscodium_tool" report \
          --live "$vscodium_settings" \
          --declared "$vscodium_declared" \
          --state-dir "$vscodium_state" \
          --out "$scratch/vscodium.md")
        if [ "$vscodium_count" -gt 0 ]; then
          cat "$scratch/vscodium.md" >> "$findings"
          finding_count=$((finding_count + vscodium_count))
        fi
      fi

      {
        printf '# NixOS drift report\n\n'
        printf 'Generated: %s\n\n' "$(date -Iseconds)"
        if [ "$finding_count" -eq 0 ]; then
          printf '## No drift detected\n'
        else
          printf '%s finding(s) need review.\n\n' "$finding_count"
          cat "$findings"
        fi
      } > "$report_tmp"
      printf 'timestamp=%s\nfindings=%s\n' \
        "$(date -Iseconds)" "$finding_count" > "$success_tmp"

      mv -f "$report_tmp" "$latest"
      mv -f "$success_tmp" "$last_success"
      printf 'NixOS drift analyzer completed: %s finding(s); report: %s\n' \
        "$finding_count" "$latest"
