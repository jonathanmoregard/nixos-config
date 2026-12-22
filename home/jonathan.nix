{ pkgs, ... }:
let
  # gh + git-over-HTTPS authenticate as the GitHub App, never as the founder.
  ghHost = import ./gh-host-token.nix { inherit pkgs; };
  githubAppMcp = import ./github-app-mcp.nix { inherit pkgs; };
  globalGitIgnore = ''
    **/.claude/settings.local.json

    # Environment files (negations must follow the glob that catches them)
    .env
    .env.*
    !.env.example
    !.env.sample
    !.env.template

    *.pem
    *.key
    *.p12
    *.pfx
    *.jks

    .git-credentials
    .netrc
    .authinfo
    .pypirc
    credentials.json
    service-account*.json

    # Terraform state (contains resolved secret values in plaintext)
    *.tfstate
    *.tfstate.backup
  '';
  # Placeholders that Claude Code's Bash sandbox mounts (/dev/null devices) at
  # the repo root for protected paths that do not exist. "!/x/" re-includes x
  # when it is a real directory, so new files under a real .claude/skills or
  # .vscode still show; a new untracked regular file x (a first .mcp.json)
  # stays hidden, as does a symlink to a directory.
  sandboxPlaceholders = [
    ".bash_profile" ".bashrc" ".gitconfig" ".gitmodules" ".idea" ".mcp.json"
    ".profile" ".ripgreprc" ".vscode" ".zprofile" ".zshrc"
    ".claude/agents" ".claude/commands" ".claude/hooks" ".claude/launch.json"
    ".claude/loop.md" ".claude/output-styles" ".claude/routines"
    ".claude/scheduled_tasks.json" ".claude/settings.json"
    ".claude/settings.local.json" ".claude/skills" ".claude/workflows"
  ];
in
{
  home.username = "jonathan";
  home.homeDirectory = "/home/jonathan";
  home.stateVersion = "25.11";

  programs.home-manager.enable = true;

  home.packages = with pkgs; [
    zsh-powerlevel10k
    nodejs_22
    pnpm
    gitleaks
    # The App-token wrapper (home/gh-host-token.nix), not pkgs.gh: it shadows
    # the system gh and fails closed without a fresh host token.
    ghHost.gh
    ghHost.credentialHelper
    # App-only credential wrapper; the pinned server itself stays off PATH.
    githubAppMcp
    direnv
    jq
    # The git-broker MCP (~/.claude/mcps/git-broker) runs every Git op
    # inside bwrap resolved from PATH and fails closed without it.
    bubblewrap
    # claude-config's agent-e2e grader parses refused Bash commands with shfmt.
    shfmt
    nerd-fonts.jetbrains-mono
    rustc
    cargo
    # The agent-e2e broker's runs take this python3 off PATH.
    python3
    uv
    # Editor: see home/vscodium.nix (package, extensions, settings, keys).
    # Left out on purpose: terraform, yt-dlp, the virt-manager/libvirtd stack.
  ];

  programs.git = {
    enable = true;
    settings = {
      user.name = "jonathanmoregard";
      user.email = "jonathan.more@hotmail.com";
      init.defaultBranch = "main";
      pull.rebase = true;
      # GitHub App token, fail closed (home/gh-host-token.nix). The empty entry
      # first resets helpers configured earlier (system config, `gh auth
      # setup-git`), so nothing answers for github.com ahead of the App token.
      credential."https://github.com".helper = [ "" "${ghHost.credentialHelper}/bin/gh-app-credential" ];
      # Send path=OWNER/NAME.git to the helper: one App installation covers
      # one owner, so the token is picked per owner (personal or org).
      credential."https://github.com".useHttpPath = true;
      # https only, so every fetch and push goes through the App token. The
      # founder's SSH key is not on GitHub, so these spellings would fail
      # anyway.
      url."https://github.com/".insteadOf = [
        "git@github.com:"
        "ssh://git@github.com/"
        "ssh://github.com/"
        "git@ssh.github.com:"
        "ssh://git@ssh.github.com:443/"
      ];
      core.hooksPath = "~/.config/git/hooks";
      core.excludesfile = "~/.config/git/ignore";

      # Hardening: agents clone third-party repos here, so repo-local git
      # config is attacker input. Everything below is an integrity check or a
      # default-deny and leaves a normal fetch, commit or push unchanged.

      # Separate code paths: setting one does not cover the others.
      transfer.fsckObjects = true;
      fetch.fsckObjects = true;
      receive.fsckObjects = true;
      # Bundle-URI lets a server redirect a clone to fetch part of the
      # history from an arbitrary URL it names. Nothing here needs it.
      transfer.bundleURI = false;
      fetch.prune = true;

      # Default-deny transports. git:// is unauthenticated; ext:: runs a
      # command named in the remote URL. `file` stays at `user` so local clones
      # and worktrees work while submodule contexts cannot reach it.
      protocol.version = 2;
      protocol.allow = "never";
      protocol.https.allow = "always";
      protocol.ssh.allow = "always";
      protocol.file.allow = "user";
      protocol.git.allow = "never";
      protocol.ext.allow = "never";
      http.sslVerify = true;

      # core.fsmonitor names a command git runs on status and diff, and a
      # cloned repo can set it repo-locally. Nothing here uses it.
      core.fsmonitor = false;
      core.protectNTFS = true;
      core.protectHFS = true;

      # CVE-2024-32002: a crafted submodule can write into .git/hooks
      # during a recursive clone. No repo here uses submodules.
      submodule.recurse = false;
      # Refuse a bare repo unless GIT_DIR names it: a hostile repo can commit a
      # bare repo inside itself, and discovery would run its hooks, fsmonitor
      # and diff.external on an ordinary `git status`. The cost: `git -C
      # ~/Repos/nixos-config` is refused, so callers anchor on the `main`
      # worktree (`ncfg` below); GIT_DIR=<bare> is the escape hatch for
      # recreating `main`.
      safe.bareRepository = "explicit";

      # Never guess an identity from hostname/username: an agent commit carries
      # the configured author or fails loudly.
      user.useConfigOnly = true;

      # Forensics. reflogExpireUnreachable covers entries orphaned by
      # force-push, reset and rebase; the default is 30 days.
      gc.reflogExpire = "180.days";
      gc.reflogExpireUnreachable = "90.days";
    };
  };

  # Second line of defence behind the gitleaks pre-commit hook: gitleaks
  # catches secrets by content, this catches well-known filenames, in every
  # repo. .npmrc is not ignored: pnpm workspaces commit one. gitleaks covers
  # its `_authToken=` case.
  home.file.".config/git/ignore".text = globalGitIgnore;

  # Claude's sandboxed Bash points core.excludesFile here (claude-config
  # settings env); host git keeps the file above. core.excludesFile
  # replaces the global ignore, so this one carries it too.
  home.file.".config/git/ignore-claude-sandbox".text = globalGitIgnore
    + pkgs.lib.concatMapStrings (p: "/${p}\n!/${p}/\n") sandboxPlaceholders;

  # Loads nvm so node-based husky hooks find the right binary from any shell.
  home.file.".huskyrc".text = ''
    export NVM_DIR="$HOME/.nvm"
    [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
  '';

  home.file.".config/git/hooks/pre-commit" = {
    executable = true;
    text = ''
      #!/usr/bin/env bash
      ${pkgs.gitleaks}/bin/gitleaks git --staged --redact --no-banner
      if [ $? -ne 0 ]; then
        echo ""
        echo "gitleaks: potential secret detected — commit blocked."
        echo "To bypass (only if you're sure): git commit --no-verify"
        exit 1
      fi
    '';
  };

  programs.zsh = {
    enable = true;
    autosuggestion.enable = true;
    syntaxHighlighting.enable = true;

    oh-my-zsh = {
      enable = true;
      plugins = [ "git" ];
    };

    shellAliases = {
      ll = "ls -la";
      rebuild = "sudo nixos-rebuild switch --flake /etc/nixos#vm";
      update = "sudo nix flake update /etc/nixos && sudo nixos-rebuild switch --flake /etc/nixos#vm";
      drift = "cat ~/.local/share/nixos-drift-analyzer/latest.md 2>/dev/null || echo 'No drift report yet.'";
    };

    loginExtra = ''
      _nixos_drift_check() {
        # Interactive logins only: a scripted login shell (su - jonathan -c ...)
        # must get clean stdout.
        [[ -o interactive ]] || return 0

        local warnings=()

        local imperative
        imperative=$(nix-env --query 2>/dev/null | grep -v '^$')
        if [[ -n "$imperative" ]]; then
          warnings+=("Imperative nix-env installs (not in flake, lost on rebuild):\n$(echo "$imperative" | sed 's/^/    /')")
        fi

        if [[ -d "$HOME/.local/bin" ]] && [[ -n "$(ls -A "$HOME/.local/bin" 2>/dev/null)" ]]; then
          warnings+=("~/.local/bin has files — check if these should be in home.packages")
        fi

        # Show the latest report only when the success heartbeat says findings
        # exist; latest.md is published on clean runs too.
        local report="$HOME/.local/share/nixos-drift-analyzer/latest.md"
        local drift_state="$HOME/.local/state/nixos-drift-analyzer/last-success"
        local findings_line=""
        local findings=""
        if [[ -f "$drift_state" ]]; then
          findings_line=$(grep -m1 '^findings=' "$drift_state" 2>/dev/null)
          findings="''${findings_line#findings=}"
        fi
        case "$findings" in
          ""|*[!0-9]*|0) ;;
          *)
            if [[ -f "$report" ]]; then
              warnings+=("Drift report available: $report")
            fi
            ;;
        esac

        if [[ ''${#warnings[@]} -gt 0 ]]; then
          echo ""
          echo "  NixOS drift warning — the following may be lost on rebuild:"
          for w in "''${warnings[@]}"; do
            echo "  * $w"
          done
          echo "  Encode these in your flake: /home/jonathan/Repos/nixos-config"
          echo ""
        fi
      }
      _nixos_drift_check
    '';

    initContent = ''
      source ${pkgs.zsh-powerlevel10k}/share/zsh-powerlevel10k/powerlevel10k.zsh-theme
      [[ -f ~/.p10k.zsh ]] && source ~/.p10k.zsh

      # claude: clear, then add --continue unless the caller selected a session
      # (--continue would override --resume <sid>); claudee starts fresh. -p counts,
      # so a scripted call never continues a prior conversation. Modifiers
      # (--fork-session, --bg) select nothing. Single-dash words match clusters and
      # attached values (-cv, -r<sid>); a false positive like -dp only costs a fresh
      # session. home/claude-egress-slice.nix calls this predicate too.
      _claude_selects_session() {
        local arg
        for arg in "$@"; do
          case "$arg" in
            --)                                             return 1 ;;
            --continue|--print)                             return 0 ;;
            --resume|--resume=*|--session-id|--session-id=*) return 0 ;;
            --from-pr|--from-pr=*|--teleport|--teleport=*)   return 0 ;;
            --cloud|--cloud=*)                               return 0 ;;
            --*)                                                      ;;
            -*[crp]*)                                        return 0 ;;
          esac
        done
        return 1
      }

      claude() {
        clear
        if _claude_selects_session "$@"; then
          command claude "$@"
        else
          command claude --continue "$@"
        fi
      }
      claudee() { clear; command claude "$@"; }

      # safe.bareRepository = explicit refuses git -C ~/Repos/nixos-config, so
      # worktree operations go through the main worktree:
      #   ncfg fetch origin main
      #   ncfg worktree add ~/Repos/nixos-config-worktrees/foo -b feat/foo origin/main
      ncfg() { git -C "$HOME/Repos/nixos-config-worktrees/main" "$@"; }
    '';

    envExtra = ''
      export ANDROID_HOME="$HOME/Android/Sdk"
      export PATH="$PATH:$ANDROID_HOME/emulator:$ANDROID_HOME/platform-tools"
      # Prepended so self-updating user installs (the claude-code native
      # installer) win over nix packages.
      export PATH="$HOME/.local/bin:$PATH"
    '';
  };

  home.file.".p10k.zsh".source = ../dotfiles/p10k.zsh;
}
