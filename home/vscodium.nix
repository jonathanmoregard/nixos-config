# Editor: VSCodium, with extensions and keybindings declared and settings
# declared-but-extensible. Extensions come from nixpkgs, as Open VSX lacks
# GitLens.
#
# settings.json is home-manager's mutableUserSettings, re-merged at each
# activation: declared keys win, undeclared ones (set in the UI or by an
# extension) survive until a fresh install. home/vscodium-drift-tool.py records
# UI edits the merge reverts and reports undeclared keys as the promotion
# queue. The merge writes jq output, so comments in settings.json are lost, and
# a setting worth pinning is declared even at its default.
{ config, lib, modulesPath, pkgs, ... }:
let
  jsonFormat = pkgs.formats.json { };

  # The script home/claude-egress-slice.nix hands the zsh `claude()`, imported
  # so the systemd-run invocation exists once.
  claudeEgressLaunch = import ./claude-egress-launch.nix { inherit pkgs; };

  # A binary the extension spawns, in its own file so the check lane drives the
  # exact derivation the editor runs.
  rustAnalyzerDevshell = import ./rust-analyzer-devshell.nix { inherit pkgs; };

  # Shared with home/drift-analyzer.nix: the recorder and the reporter must
  # agree on what counts as drift.
  driftTool = import ./vscodium-drift-tool.nix { inherit pkgs; };

  settings = {
    "editor.formatOnSave" = true;
    "editor.multiCursorModifier" = "ctrlCmd";
    "editor.mouseWheelZoom" = true;
    "editor.cursorBlinking" = "smooth";
    # Keep a peek window open until dismissed instead of on first navigation.
    "editor.stablePeek" = true;
    # Middle mouse is held to dictate; no primary-selection paste.
    "editor.selectionClipboard" = false;
    # Markup and prose get formatted on demand, not on every save.
    "[html]" = {
      "editor.formatOnSave" = false;
      "editor.defaultFormatter" = "esbenp.prettier-vscode";
    };
    "[xml]" = { "editor.formatOnSave" = false; };
    "[plaintext]" = { "editor.formatOnSave" = false; };
    "[json]" = { "editor.defaultFormatter" = "vscode.json-language-features"; };
    "[jsonc]" = { "editor.defaultFormatter" = "esbenp.prettier-vscode"; };
    "[javascript]" = { "editor.defaultFormatter" = "esbenp.prettier-vscode"; };

    # Preview tabs replace themselves on the next click, which loses the file
    # you were reading; open everything as a real tab instead.
    "workbench.editor.enablePreview" = false;
    "workbench.editor.enablePreviewFromQuickOpen" = false;
    # Many worktrees are open at once, so the window title names the repo.
    "window.title" = "\${activeEditorMedium}\${separator}\${rootName}";
    "workbench.colorTheme" = "One Dark Pro";
    "oneDarkPro.vivid" = false;
    "workbench.iconTheme" = "vscode-icons";
    "vsicons.dontShowNewVersionMessage" = true;
    "editor.tokenColorCustomizations" = {
      "[One Dark Pro]" = {
        textMateRules = [
          {
            scope = [ "keyword.operator" ];
            # https://coolors.co/ab9df2-495867-fc6a67-78e8c6-fee440
            settings.foreground = "#dcb97d";
          }
        ];
      };
    };
    # Diff colours: the stock green/red pair is hard to separate at a glance.
    "workbench.colorCustomizations" = {
      "diffEditor.removedTextBackground" = "#ff000066";
      "diffEditor.insertedTextBackground" = "#00809b66";
    };

    "files.trimFinalNewlines" = true;
    "explorer.confirmDelete" = false;
    "explorer.confirmDragAndDrop" = false;
    # Whitespace-only changes are real changes when reviewing a diff.
    "diffEditor.ignoreTrimWhitespace" = false;

    "terminal.integrated.defaultProfile.linux" = "zsh";

    "git.autofetch" = true;
    "git.confirmSync" = false;
    "git.enableSmartCommit" = true;
    # GitLens earns its place in the sidebar, not as inline noise on the
    # current line or a code lens above every symbol.
    "gitlens.currentLine.enabled" = false;
    "gitlens.currentLine.format" = "\${author}, \${agoOrDate} ";
    "gitlens.codeLens.authors.enabled" = false;
    "gitlens.codeLens.recentChange.enabled" = false;

    # Keys whose wrong value silently removes a guard, declared so the merge
    # re-asserts them: an undeclared one set in the UI sticks, even from a "Don't
    # ask again" checkbox. Most equal the default, so pinning only refuses a later
    # change.
    #
    # Workspace trust stops a cloned repo's tasks, debug configs and extension
    # code from running on open. startupPrompt stays undeclared: every other value
    # only prompts more.
    "security.workspace.trust.enabled" = true;
    "security.workspace.trust.untrustedFiles" = "prompt";
    "security.workspace.trust.emptyWindow" = true;
    # Opening a file:// or a remote-protocol URL is a code path, not a
    # navigation; keep the confirmation.
    "security.promptForLocalFileProtocolHandling" = true;
    "security.promptForRemoteFileProtocolHandling" = true;
    # A folder that auto-runs a task on open is code execution from a `git
    # clone`. "off" is the default, and the schema's `restricted: true` keeps a
    # workspace from setting it.
    "task.allowAutomaticTasks" = "off";
    # The two non-defaults: extensions come from the read-only store, so an update
    # check only invites an unmanaged second copy. `autoUpdate` is a string enum.
    # Set here, not through enableUpdateCheck/enableExtensionUpdateCheck, which the
    # mkForce'd activation entry below would make inert.
    "extensions.autoUpdate" = "off";
    "extensions.autoCheckUpdates" = false;
    # The gitleaks pre-commit hook guards this public repo's history, and
    # --no-verify from a GUI checkbox would skip it.
    "git.allowNoVerifyCommit" = false;
    "git.confirmNoVerifyCommit" = true;
    "git.allowForcePush" = false;
    "git.confirmForcePush" = true;
    # Never let the editor be the thing that stops verifying TLS.
    "http.proxyStrictSSL" = true;
    # "off" is already VSCodium's default, unlike upstream VS Code's "all".
    "telemetry.telemetryLevel" = "off";
    # A live true would let editor-started sessions skip every permission prompt
    # and survive every deploy. initialPermissionMode stays undeclared so the CLI's
    # default applies; the drift tool reports a live value.
    "claudeCode.allowDangerouslySkipPermissions" = false;

    # Launch through the egress wrapper so an editor-spawned session lands in
    # claude-egress.slice like a terminal one; otherwise the nftables rule
    # bound to that cgroup never sees its traffic.
    "claudeCode.claudeProcessWrapper" = "${claudeEgressLaunch}/bin/claude-egress-launch";
    "claudeCode.preferredLocation" = "sidebar";
    "chat.fontSize" = 16;
    # Editor-started sessions get their own config directory
    # (home/claude-codium-config.nix). The extension ignores a relative
    # CLAUDE_CONFIG_DIR, so it is built from homeDirectory. Declared, so the merge
    # re-asserts the array: a UI edit could point the editor's Claude at an
    # attacker-chosen config or inject environment into it.
    "claudeCode.environmentVariables" = [
      {
        name = "CLAUDE_CONFIG_DIR";
        value = "${config.home.homeDirectory}/.local/state/claude-codium";
      }
    ];

    # Runs the pinned server inside the workspace's devShell.
    "rust-analyzer.server.path" = "${rustAnalyzerDevshell}/bin/rust-analyzer-devshell";
    "rust-analyzer.inlayHints.chainingHints.enable" = false;
    "rust-analyzer.inlayHints.typeHints.enable" = false;

    # nix-ide shells out to the language server by name, and a VSCodium started
    # from the desktop menu does not inherit the interactive PATH, so point it
    # at the store path directly.
    "nix.enableLanguageServer" = true;
    "nix.serverPath" = "${pkgs.nil}/bin/nil";
    # No nix formatter is declared here on purpose: this repo has no
    # formatting convention, so formatOnSave stays a no-op for .nix.
  };

  keybindings = [
    # Quick-open moves to ctrl+t; symbol search gives up the key.
    { key = "ctrl+t"; command = "-workbench.action.showAllSymbols"; }
    { key = "ctrl+t"; command = "workbench.action.quickOpen"; }
    {
      key = "ctrl+t";
      command = "workbench.action.quickOpenNavigateNextInFilePicker";
      when = "inFilesPicker && inQuickOpen";
    }

    { key = "ctrl+m ctrl+o"; command = "editor.foldAll"; when = "editorTextFocus && foldingEnabled"; }
    { key = "ctrl+o ctrl+m"; command = "editor.unfoldAll"; when = "editorTextFocus && foldingEnabled"; }
    {
      key = "ctrl+shift+k";
      command = "workbench.files.action.collapseExplorerFolders";
      when = "explorerViewletVisible";
    }

    { key = "ctrl+shift+w"; command = "-workbench.action.closeWindow"; }
    { key = "ctrl+shift+w"; command = "workbench.action.closeAllEditors"; }
    { key = "ctrl+shift+s"; command = "-workbench.action.files.saveAs"; }
    { key = "ctrl+shift+s"; command = "-workbench.action.files.saveLocalFile"; when = "remoteFileDialogVisible"; }
    { key = "ctrl+shift+s"; command = "workbench.action.files.saveAll"; }

    # Rename on a ctrl+r chord, which means ctrl+r's own defaults have to go.
    { key = "ctrl+r"; command = "-workbench.action.openRecent"; }
    { key = "ctrl+r"; command = "-workbench.action.reloadWindow"; when = "isDevelopment"; }
    {
      key = "ctrl+r ctrl+r";
      command = "editor.action.rename";
      when = "editorHasRenameProvider && editorTextFocus && !editorReadonly";
    }
    {
      key = "f2";
      command = "-editor.action.rename";
      when = "editorHasRenameProvider && editorTextFocus && !editorReadonly";
    }

    { key = "ctrl+shift+backspace"; command = "workbench.action.navigateBack"; }
    { key = "ctrl+alt+-"; command = "-workbench.action.navigateBack"; }

    { key = "ctrl+shift+g"; command = "git.sync"; }

    { key = "enter"; command = "jumpToNextSnippetPlaceholder"; when = "editorTextFocus && hasNextTabstop && inSnippetMode"; }

    # Zoom is mouse-wheel only (editor.mouseWheelZoom above), so the keyboard
    # zoom bindings stop stealing ctrl+- and ctrl++.
    { key = "ctrl+numpad_subtract"; command = "-workbench.action.zoomOut"; }
    { key = "ctrl+-"; command = "-workbench.action.zoomOut"; }
    { key = "ctrl+numpad_add"; command = "-workbench.action.zoomIn"; }
    { key = "ctrl+[Minus]"; command = "-workbench.action.zoomIn"; }
    { key = "ctrl+shift+0"; command = "-workbench.action.zoomIn"; }
  ];

  # Byte-identical to what the module merges, so the recorder diffs against
  # what the merge applies. Upstream's mergedUserSettings adds keys only when
  # enableUpdateCheck or enableExtensionUpdateCheck is false, and both stay
  # unset; anything a future home-manager injects shows up as undeclared drift.
  declaredSettings =
    jsonFormat.generate "vscodium-declared-settings.json" settings;

  # Spelled exactly as mkVscodeModule spells them, so the `force` override
  # below lands on the module's own attribute rather than a near-miss.
  userDir = "${config.xdg.configHome}/VSCodium/User";
  settingsPath = "${userDir}/settings.json";
  keybindingsPath = "${userDir}/keybindings.json";

  # $XDG_STATE_HOME durability: survives reboot and deploy (nothing declares
  # it), gone on a fresh install.
  driftDir = "${config.home.homeDirectory}/.local/state/vscodium-drift";
  mergeFailedMarker = "${driftDir}/merge-failed.json";

  # Upstream's merge function, imported rather than reimplemented: it parses
  # JSON5, writes through a symlink, and snapshots first so a file changed
  # mid-activation is detected instead of clobbered.
  mutableSettingsFn = import
    "${modulesPath}/programs/vscode/mutableSettings.nix"
    {
      inherit lib pkgs;
      name = "VSCodium";
    };

  # Both variables are tested: home-manager exports DRY_RUN and tests `[[ -v
  # DRY_RUN ]]`, while DRY_RUN_CMD is deprecated. Either alone breaks once the
  # other is the one in use.
  notDryRun = ''[[ ! -v DRY_RUN && -z "''${DRY_RUN_CMD:-}" ]]'';
in
{
  programs.vscodium = {
    enable = true;

    # Defaults to true when only the default profile is set, and VSCodium would
    # then install and update extensions itself. Settings are mutable, the
    # extension set is not.
    mutableExtensionsDir = false;

    profiles.default = {
      mutableUserSettings = true;
      userSettings = settings;
      inherit keybindings;

      extensions = with pkgs.vscode-extensions; [
        rust-lang.rust-analyzer
        tamasfe.even-better-toml
        eamodio.gitlens
        jnoortheen.nix-ide
        editorconfig.editorconfig
        alefragnani.project-manager
        zhuangtongfa.material-theme
        vscode-icons-team.vscode-icons
        esbenp.prettier-vscode
        # Caddyfile grammar and language server. Its formatter spawns `caddy
        # fmt -` from $PATH, and caddy is not installed, so formatOnSave on a
        # Caddyfile reports "Caddy was not found" and leaves the text alone.
        matthewpi.caddyfile-support
        # Needs an editor >= 1.129 (overlays/vscodium.nix bumps it).
        github.vscode-pull-request-github
        anthropic.claude-code
      ];
    };
  };

  # keybindings.json stays an immutable store symlink. `force` because VSCodium
  # writes the file itself the first time the shortcuts editor saves, and a
  # real file there would abort activation and poison the deploy SHA;
  # everything worth keeping is declared above.
  home.file.${keybindingsPath}.force = true;

  # Exempts the path from the collision check (a stray file or foreign
  # symlink), but not from a directory: linkGeneration's `ln -Tsf` refuses one.
  # Keyed relative because the module derives the entry from its
  # dataFolderName; an absolute key would be a second, sourceless entry.
  home.file.".vscode-oss/extensions".force = true;

  # VSCodium creates ~/.vscode-oss/extensions itself, and a real directory
  # there stops the linker and poisons the deploy. Moved aside, not deleted,
  # since a sideloaded extension is the user's: after writeBoundary, past the
  # pre-write checks, and before linkGeneration, which needs the path free.
  home.activation.vscodiumExtensionsDirMigration =
    lib.hm.dag.entryBetween [ "linkGeneration" ] [ "writeBoundary" ] (builtins.readFile ./activation-vscodium-extensions-dir-migration.sh);

  # What the hourly probe diffs the live file against. A store symlink, so it
  # is exactly what this file declares and cannot be edited into agreement.
  home.file."${driftDir}/declared.json".source = declaredSettings;

  # Replaces the module's vscodiumMutableUserSettings entry; mkForce on one dag
  # entry leaves the rest alone. Upstream ends with `|| exit 1`, and a failed
  # activation poisons the deploy SHA. The function body is a subshell, so
  # calling it without the exit keeps its behaviour and turns a failure into a
  # drift finding. If home-manager renames the entry, ours becomes a second one;
  # tests/base.nix fails the gate on that.
  home.activation.vscodiumMutableUserSettings = lib.mkForce (
    lib.hm.dag.entryAfter [ "linkGeneration" ] (import ../lib/script.nix ./activation-vscodium-mutable-user-settings.sh {
      mutableSettingsFn = mutableSettingsFn;
      notDryRun = notDryRun;
      driftTool = driftTool;
      settingsPath = lib.escapeShellArg settingsPath;
      declaredSettings = declaredSettings;
      driftDir = lib.escapeShellArg driftDir;
      coreutils = pkgs.coreutils;
      mergeFailedMarker = lib.escapeShellArg mergeFailedMarker;
      libnotify = pkgs.libnotify;
      username = config.home.username;
    })
  );
}
