{
  description = "jonathanmoregard's NixOS config";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    home-manager.url = "github:nix-community/home-manager";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";

    agenix.url = "github:ryantm/agenix";
    agenix.inputs.nixpkgs.follows = "nixpkgs";

    # Derives each host's ciphertext from one master-identity secret, so a new
    # host needs no re-editing of every .age file.
    agenix-rekey.url = "github:oddlama/agenix-rekey";
    agenix-rekey.inputs.nixpkgs.follows = "nixpkgs";

    # Own uv2nix flakes, exposed by modules/nixos/listen-tools.nix.
    tts-tool.url = "github:jonathanmoregard/tts-tool";
    tts-tool.inputs.nixpkgs.follows = "nixpkgs";
    substack-url-tool.url = "github:jonathanmoregard/substack-url-tool";
    substack-url-tool.inputs.nixpkgs.follows = "nixpkgs";
    prose-decorate.url = "github:jonathanmoregard/prose-decorate";
    prose-decorate.inputs.nixpkgs.follows = "nixpkgs";

    # Anthropic ships an official Linux app since 2026-06-30, but not
    # via nixpkgs. `aaddrick/claude-desktop-debian` repackages the
    # upstream Linux app as `.deb`/`.rpm`/AppImage plus a Nix flake
    # with an `overlays.default` exposing `pkgs.claude-desktop` and
    # `pkgs.claude-desktop-fhs`. Tracking `main`; flake.lock pins.
    claude-desktop.url = "github:aaddrick/claude-desktop-debian";
    claude-desktop.inputs.nixpkgs.follows = "nixpkgs";

    # Lock at or above 0.149.0, the apply_patch security floor.
    codex-cli-nix.url = "github:sadjow/codex-cli-nix";

    # Search index behind aggregator_search_memory. Source only:
    # overlays/aggregator.nix builds it, because the aggregator's own
    # packages.default is a stub; its flake checks and home-manager module are
    # not used (the units are declared in this repo). This rev is what both the
    # ingest timer and aggregator-mcp run.
    #
    # To bump, edit the rev in the URL and run `nix flake lock`; `nix flake update
    # aggregator-src` re-resolves the pinned ref, changes nothing and exits 0.
    #
    # The rev also sets the cache schema, which only moves forward: a rev older
    # than cache.db fails the ingest unit (SchemaAheadError). After a schema bump,
    # queries are refused until the first aggregator-ingest tick migrates the
    # cache (`systemctl --user start aggregator-ingest.service` runs it now), and
    # an aggregator-mcp-backend.service started before the deploy keeps refusing
    # until restarted, while the health probe reports fine.
    aggregator-src = {
      url = "github:jonathanmoregard/aggregator/71ac7421bc9f116750f7315ee4bf04234211d231";
      flake = false;
    };

    # Source-only MCP servers built by overlays/source-mcp-servers.nix. Same
    # bump rule as aggregator-src: edit the rev, then `nix flake lock`.
    research-agent-src = {
      url = "github:jonathanmoregard/research-agent/6bd53594e05b78a491964ec58fda6a692aba6eb6";
      flake = false;
    };
    # The claude-config MCP servers built as one Nix package (overlays/
    # source-mcp-servers.nix) from runtime/mcps/package-lock.json. The served
    # checkout keeps deploying the rest of claude-config; this rev decides only
    # the packaged servers. Same bump rule: edit the rev, then `nix flake lock`.
    claude-config-src = {
      url = "github:jonathanmoregard/claude-config/6c779002c62c0ddb05b7bbec31498816f8dc6603";
      flake = false;
    };

    pyproject-nix.url = "github:pyproject-nix/pyproject.nix";
    pyproject-nix.inputs.nixpkgs.follows = "nixpkgs";
    uv2nix.url = "github:pyproject-nix/uv2nix";
    uv2nix.inputs.pyproject-nix.follows = "pyproject-nix";
    uv2nix.inputs.nixpkgs.follows = "nixpkgs";
    pyproject-build-systems.url = "github:pyproject-nix/build-system-pkgs";
    pyproject-build-systems.inputs.pyproject-nix.follows = "pyproject-nix";
    pyproject-build-systems.inputs.uv2nix.follows = "uv2nix";
    pyproject-build-systems.inputs.nixpkgs.follows = "nixpkgs";

    # Tracks main: the last tagged release calls pkgs.writeReferencesToFile,
    # which nixpkgs has removed.
    microvm.url = "github:astro/microvm.nix";
    microvm.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = flakeInputs@{ self, nixpkgs, home-manager, agenix, agenix-rekey, microvm,
              tts-tool, substack-url-tool, prose-decorate, claude-desktop,
              codex-cli-nix,
              aggregator-src, pyproject-nix, uv2nix, pyproject-build-systems,
              research-agent-src, claude-config-src,
              ... }:
  let
    linuxSystem = "x86_64-linux";

    # Overlays and allowUnfree are applied here, not in modules: the nixosTest
    # framework injects pkgs, which makes nixpkgs.config and nixpkgs.overlays
    # read-only inside modules, and the VM checks reuse this pkgs.
    pkgsLinux = import nixpkgs {
      system = linuxSystem;
      config.allowUnfree = true;
      # Accepts the Android SDK licence at eval time for androidenv
      # (modules/nixos/android-dev.nix), for every androidenv derivation built
      # from this pkgs.
      config.android_sdk.accept_license = true;
      overlays = [
        (import ./overlays/auphonic-cli.nix)
        (import ./overlays/coderabbit-cli.nix)
        (import ./overlays/lumo.nix)
        (import ./overlays/signal-expiry.nix)
        (import ./overlays/sandbox-runtime.nix)
        # `pkgs.dcg`, the destructive-command guard the Claude Code hooks call;
        # they fail open when it is missing.
        (import ./overlays/dcg.nix)
        # Offline DeBERTa classifier for the ~/.claude injection scans.
        (import ./overlays/prompt-injection-scan.nix)
        # Gitleaks-backed secret redaction for the ~/.claude output hooks and
        # aggregator ingest.
        (import ./overlays/secret-redact.nix)
        # Makes `linuxPackages.tuxedo-drivers` build: its Makefile splices
        # $(MAKEFLAGS) into a shell recipe, which breaks on nixpkgs'
        # module-signing flag.
        (import ./overlays/tuxedo-drivers.nix)
        # Newer than nixpkgs: the GitHub PR review extension needs >= 1.129.
        (import ./overlays/vscodium.nix)
        # Makes cinnamon-common validate tooltip markup before enabling it:
        # CopyQ puts the clipboard text in its tray tooltip, where a copied
        # '&' or '<' broke Pango.
        (import ./overlays/cinnamon-tooltip-markup.nix)
        # Native Codex CLI package with prebuilt store paths from the
        # codex-cli Cachix cache.
        codex-cli-nix.overlays.default
        # A plain `pkgs.aggregator`, so modules need no flake-input specialArgs.
        (import ./overlays/aggregator.nix {
          inherit pyproject-nix uv2nix pyproject-build-systems;
          src = aggregator-src;
        })
        # PyPI-only MCP servers, hash-locked from pkgs/mcp-servers/<name>/uv.lock.
        (import ./overlays/mcp-servers.nix {
          inherit pyproject-nix uv2nix pyproject-build-systems;
        })
        (import ./overlays/source-mcp-servers.nix {
          inherit pyproject-nix uv2nix pyproject-build-systems research-agent-src
            claude-config-src;
        })
        claude-desktop.overlays.default
        (final: prev: {
          tts-tool = tts-tool.packages.${linuxSystem}.default;
          substack-url-tool = substack-url-tool.packages.${linuxSystem}.default;
          prose-decorate = prose-decorate.packages.${linuxSystem}.default;
        })
      ];
    };

    # The daily driver. The VM test harness boots this host's configuration
    # (tests/lib/workstation-vm.nix) and the drift-gate checks below read
    # what it deploys. Moving to a new laptop: add its hosts/<name>, give it
    # a nixosConfigurations entry, and change this one line.
    primaryHost = "tuxedo";

    # The flake-level modules every workstation shares, around its
    # hosts/<name>/default.nix (hardware + identity, importing
    # profiles/workstation). The VM harness imports the same list.
    workstationModules = [
      ./modules/common.nix
      agenix.nixosModules.default
      agenix-rekey.nixosModules.default
      { environment.systemPackages = [ agenix.packages.${linuxSystem}.default ]; }
      microvm.nixosModules.host
      home-manager.nixosModules.home-manager
      {
        home-manager.useGlobalPkgs = true;
        home-manager.useUserPackages = true;
        home-manager.users.jonathan = import ./home/jonathan-linux.nix;
      }
    ];

    # A replacement laptop is one more `mkWorkstation ./hosts/<name>/default.nix`.
    mkWorkstation = hostModule: nixpkgs.lib.nixosSystem {
      system = linuxSystem;
      pkgs = pkgsLinux;
      specialArgs = { inherit microvm; };
      modules = [ hostModule ] ++ workstationModules;
    };
    primaryConfig = self.nixosConfigurations.${primaryHost}.config;
  in {
    # NixOS VM (headless, QEMU/KVM)
    nixosConfigurations.vm = nixpkgs.lib.nixosSystem {
      system = linuxSystem;
      pkgs = pkgsLinux;
      modules = [
        ./hosts/vm/default.nix
        ./modules/common.nix
        ./modules/nixos/vm-tweaks.nix
        agenix.nixosModules.default
        agenix-rekey.nixosModules.default
        { environment.systemPackages = [ agenix.packages.${linuxSystem}.default ]; }
        home-manager.nixosModules.home-manager
        {
          home-manager.useGlobalPkgs = true;
          home-manager.useUserPackages = true;
          home-manager.users.jonathan = import ./home/jonathan-linux.nix;
        }
      ];
    };

    # Dell Latitude 7440 laptop — daily driver
    nixosConfigurations.dellan = mkWorkstation ./hosts/dellan/default.nix;

    # TUXEDO InfinityBook Pro AMD Gen10 — Dellan's successor
    nixosConfigurations.tuxedo = mkWorkstation ./hosts/tuxedo/default.nix;

    # VM e2e tests, one per feature, each a tests/<feature>.nix wired here. CI
    # builds only the lanes in ci.yml's vm-minimal matrix.
    checks.${linuxSystem} =
      let
        mkLane = path: import path {
          pkgs = pkgsLinux;
          inputs = {
            inherit nixpkgs home-manager agenix agenix-rekey microvm;
            # What the full-host lanes boot: tests/lib/workstation-vm.nix.
            workstation = {
              host = primaryHost;
              modules = workstationModules;
            };
          };
        };
      in {
        vm-base = mkLane ./tests/base.nix;
        vm-auto-deploy  = mkLane ./tests/auto-deploy.nix;
        vm-camera-relay = mkLane ./tests/camera-relay.nix;
        vm-desktop      = mkLane ./tests/desktop.nix;
        vm-keyring      = mkLane ./tests/keyring.nix;
        vm-kitty        = mkLane ./tests/kitty.nix;
        vm-claude-pane  = mkLane ./tests/claude-pane.nix;
        vm-autodoro     = mkLane ./tests/autodoro.nix;
        vm-microvm      = mkLane ./tests/microvm.nix;
        vm-research-egress = mkLane ./tests/research-egress.nix;
        vm-listen-tools = mkLane ./tests/listen-tools.nix;
        vm-android-dev  = mkLane ./tests/android-dev.nix;
        vm-claude-egress = mkLane ./tests/claude-egress.nix;
        vm-nix-gc       = mkLane ./tests/nix-gc.nix;
        vm-claude-mcp-import = mkLane ./tests/claude-mcp-import.nix;
        vm-security-batch = mkLane ./tests/security-batch.nix;
        vm-unit-failure = mkLane ./tests/unit-failure.nix;
        vm-sandbox-seccomp = mkLane ./tests/sandbox-seccomp.nix;

        # Eval-time assertion: jonathan's sudo password is the only gate between
        # an agent running as jonathan and root, so a published initialPassword
        # must never apply to this host. Throwaway hosts (hosts/vm,
        # tests/lib/common.nix, feature-vm) keep theirs. `throwIf`, not
        # `assertions`: vmVariant re-evaluates the host via extendModules, and
        # feature-vm.nix sets an initialPassword there.
        dellan-initial-password-null =
          let
            ip = self.nixosConfigurations.dellan.config.users.users.jonathan.initialPassword;
          in
          nixpkgs.lib.throwIf (ip != null) ''
            hosts/dellan: users.users.jonathan.initialPassword is ${builtins.toJSON ip}, must be null.
            jonathan's sudo password is the only gate between an agent running as
            jonathan and root; a literal in the config is a
            world-readable /nix/store fact. Set a real password with `passwd`, or supply
            `hashedPasswordFile` — do not put a plaintext default back in profiles/base.nix.
          ''
            (pkgsLinux.runCommand "dellan-initial-password-null" { } "touch $out");
        claude-mcp-policy = import ./tests/claude-mcp-policy {
          pkgs = pkgsLinux;
          hostConfig = primaryConfig;
          inherit claude-config-src;
        };
        feature-vm-ctl = import ./tests/feature-vm-ctl.nix { pkgs = pkgsLinux; };
        feature-vm-research-source =
          let
            launcher = self.apps.${linuxSystem}.feature-vm.program;
          in
          pkgsLinux.runCommand "feature-vm-research-source" { } (import ./lib/script.nix ./feature-vm-research-source.sh {
            launcher = launcher;
          });
        # The cache is public, so no host may set a global post-build-hook: it
        # would push every local build, private flakes' outputs included.
        no-global-cache-push =
          let
            hooks = nixpkgs.lib.mapAttrs (_: h: h.config.nix.settings.post-build-hook or null)
              { inherit (self.nixosConfigurations) dellan tuxedo; };
            offenders = nixpkgs.lib.filterAttrs (_: v: v != null && v != "") hooks;
          in
          nixpkgs.lib.throwIf (offenders != { }) ''
            nix.settings.post-build-hook is set on ${builtins.concatStringsSep ", " (builtins.attrNames offenders)}.
            A global post-build-hook pushes EVERY local build to the public cachix cache,
            including private flakes. CI's push:main run is the
            only cache writer.
          ''
            (pkgsLinux.runCommand "no-global-cache-push" { } "touch $out");
        ai-throttle = import ./tests/ai-throttle.nix { pkgs = pkgsLinux; };
        cache-publisher-unit = pkgsLinux.runCommand "cache-publisher-unit" {
          nativeBuildInputs = [ pkgsLinux.python3 pkgsLinux.nix ];
        } (import ./lib/script.nix ./cache-publisher-unit.sh {
          cache_publisher_py = ./scripts/cache-publisher.py;
          test_publisher_py = ./tests/cache-publisher/test_publisher.py;
        });
        vm-cache-publisher = mkLane ./tests/cache-publisher.nix;
        worktree-sweep = import ./tests/worktree-sweep.nix {
          pkgs = pkgsLinux;
          sweepScript = import ./home/worktree-sweep-script.nix { pkgs = pkgsLinux; };
          # Drift gate: the harness asserts the deployed user unit execs
          # exactly the derivation under test.
          deployedExecStart = primaryConfig
            .home-manager.users.jonathan
            .systemd.user.services.worktree-sweep.Service.ExecStart;
        };
        cargo-target-sweep = import ./tests/cargo-target-sweep.nix {
          pkgs = pkgsLinux;
          sweepScript = import ./home/cargo-target-sweep-script.nix { pkgs = pkgsLinux; };
          # Drift gate: the harness asserts the deployed user unit execs
          # exactly the derivation under test.
          deployedExecStart = primaryConfig
            .home-manager.users.jonathan
            .systemd.user.services.cargo-target-sweep.Service.ExecStart;
          # Schedule gate: the harness asserts this sweep and worktree-sweep
          # do not share a window, since both walk the same trees.
          deployedTimer = primaryConfig
            .home-manager.users.jonathan
            .systemd.user.timers.cargo-target-sweep.Timer;
          worktreeSweepTimer = primaryConfig
            .home-manager.users.jonathan
            .systemd.user.timers.worktree-sweep.Timer;
        };
        appimage-cache-prune = import ./tests/appimage-cache-prune.nix {
          pkgs = pkgsLinux;
          pruneScript = import ./home/appimage-cache-prune-script.nix { pkgs = pkgsLinux; };
          deployedExecStart = primaryConfig
            .home-manager.users.jonathan
            .systemd.user.services.appimage-cache-prune.Service.ExecStart;
        };
        beeper-launch = import ./tests/beeper-launch.nix {
          pkgs = pkgsLinux;
          launcher = import ./home/beeper-launcher.nix { pkgs = pkgsLinux; };
          deployedMenu = primaryConfig
            .home-manager.users.jonathan
            .xdg.dataFile."applications/Beeper.desktop".source;
          deployedAutostart = primaryConfig
            .home-manager.users.jonathan
            .home.file.".config/autostart/beeper.desktop".text;
        };
        kitty-scripts = import ./tests/kitty-scripts.nix {
          pkgs = pkgsLinux;
          # Drift gate: exercises the packages the primary host installs.
          hmPackages = primaryConfig
            .home-manager.users.jonathan.home.packages;
          # The rc pair the primary host deploys. The restored-claude launcher
          # sources it from a non-interactive zsh; an rc that stops defining
          # `_claude_slice` there would un-confine every restored Claude Code
          # pane, and phase L catches that.
          deployedZshrc = primaryConfig
            .home-manager.users.jonathan.home.file."./.zshrc".source;
          # Read by every zsh; it sets ZSH, ZSH_CACHE_DIR and the PATH the
          # launcher finds `claude` on, so the rc needs it to behave as deployed.
          deployedZshenv = primaryConfig
            .home-manager.users.jonathan.home.file."./.zshenv".source;
        };
        rust-analyzer-devshell = import ./tests/rust-analyzer-devshell.nix {
          pkgs = pkgsLinux;
          raDevshell = import ./home/rust-analyzer-devshell.nix { pkgs = pkgsLinux; };
          # Drift gate: the server path from the declared option. With
          # mutableUserSettings there is no single deployed settings.json; the
          # live file merges this set with the user's own edits.
          deployedSettings =
            pkgsLinux.writeText "deployed-vscodium-settings.json"
              (builtins.toJSON (
                primaryConfig
                  .home-manager.users.jonathan
                  .programs.vscodium.profiles.default.userSettings
              ));
        };
        vscodium-drift-tool = import ./tests/vscodium-drift-tool.nix {
          pkgs = pkgsLinux;
          # The derivation both call sites import, so the `python3 -I`
          # wrapper and the json5 in its closure are under test too.
          driftTool = import ./home/vscodium-drift-tool.nix { pkgs = pkgsLinux; };
        };
        secrets-no-dead-credentials = import ./tests/secrets-no-dead-credentials.nix {
          pkgs = pkgsLinux;
          declaredSecrets = builtins.attrNames
            primaryConfig.age.secrets;
        };
        offline-ai = let tuxedo = self.nixosConfigurations.tuxedo.config; in import ./tests/offline-ai.nix {
          pkgs = pkgsLinux;
          offlineAi = tuxedo.system.build.offline-ai;
          libraryServe = tuxedo.system.build.offline-ai-library-serve;
          libraryFetch = tuxedo.system.build.offline-ai-library-fetch;
          # The never-two-loaded invariant, read from the deployed units: each
          # model unit's Conflicts=, and the markers one gated user service and
          # one gated system unit test for. A missing attribute reads as empty,
          # so the harness reports it instead of failing to evaluate.
          conflicts = {
            small = tuxedo.systemd.user.services.offline-ai-llm.unitConfig.Conflicts or [ ];
            coder = tuxedo.systemd.user.services.offline-ai-llm-coder.unitConfig.Conflicts or [ ];
          };
          # Conflicts= alone orders nothing; After= is what makes systemd run
          # the stop job before the start job.
          after = {
            small = tuxedo.systemd.user.services.offline-ai-llm.unitConfig.After or [ ];
            coder = tuxedo.systemd.user.services.offline-ai-llm-coder.unitConfig.After or [ ];
          };
          gatedUserDropIn = tuxedo.home-manager.users.jonathan.xdg.configFile
            ."systemd/user/local-stt.service.d/offline-ai.conf".text or "";
          gatedSystemConditions = tuxedo.systemd.services."microvm@research-agent".unitConfig.ConditionPathExists or [ ];
        };
        offline-ai-smoke = import ./tests/offline-ai-smoke.nix {
          pkgs = pkgsLinux;
          smoke = self.nixosConfigurations.tuxedo.config.system.build.offline-ai-smoke;
        };
        local-stt = import ./tests/local-stt.nix {
          pkgs = pkgsLinux;
          routerCommand = self.nixosConfigurations.tuxedo.config
            .systemd.user.services.local-stt.serviceConfig.ExecStart;
        };
        # TEST_MODE=1 skips the network, eval and gh steps a nix sandbox cannot
        # run. Drift gate: the binary must be the one in the primary host's
        # systemPackages.
        add-secret-smoke =
          let
            addSecretPkg = import ./home/add-secret.nix { pkgs = pkgsLinux; };
            hostPkgs = primaryConfig
              .environment.systemPackages;
            matches = builtins.filter
              (p: (p.name or "") == "add-secret") hostPkgs;
          in
            if matches == []
            then throw "add-secret not on ${primaryHost}'s PATH — did environment.systemPackages get pruned?"
            else import ./tests/add-secret-smoke.nix {
              pkgs = pkgsLinux;
              inherit addSecretPkg;
              deployedBin = "${builtins.head matches}/bin/add-secret";
            };
        github-app-broker = import ./tests/github-app-broker.nix { pkgs = pkgsLinux; };
        github-app-mint = import ./tests/github-app-mint.nix { pkgs = pkgsLinux; };
        # Not a VM lane: runtime-invocation harness for the GitHub App MCP
        # wrapper. Uses a fake relay to prove config failures, owner routing
        # and the header it sends to the App key broker.
        github-app-mcp =
          let
            homePkgs = primaryConfig
              .home-manager.users.jonathan.home.packages;
            matches = builtins.filter
              (p: (p.name or "") == "github-app-mcp-server") homePkgs;
          in
            if matches == []
            then throw "github-app-mcp-server not on ${primaryHost}'s PATH — did home.packages get pruned?"
            else import ./tests/github-app-mcp.nix {
              pkgs = pkgsLinux;
              deployedBin = "${builtins.head matches}/bin/github-app-mcp-server";
            };
        prompt-injection-scan = import ./tests/prompt-injection-scan.nix {
          pkgs = pkgsLinux;
        };
        secret-redact = import ./tests/secret-redact.nix {
          pkgs = pkgsLinux;
        };
        # Not a VM lane: the packaged agent-e2e-broker scrub finds its
        # redaction client and keeps a harmless run file. Seconds.
        agent-e2e-broker-scrub = import ./tests/agent-e2e-broker-scrub.nix {
          pkgs = pkgsLinux;
        };
        mcp-wrappers-start = import ./tests/mcp-wrappers-start.nix {
          pkgs = pkgsLinux;
        };
        # Not a VM lane: the research-agent security sweep's verdict logic
        # (modules/nixos/security-batch/research-agent.sh) against fake
        # vulnix / systemd-analyze — seed, new CVE, accepted, score
        # regression, tool errors. The module itself: vm-security-batch.
        security-batch-research-agent = import ./tests/security-batch-research-agent.nix {
          pkgs = pkgsLinux;
          runnerScript = ./modules/nixos/security-batch/research-agent.sh;
          # Drift gate: the package the primary host deploys.
          runnerPackage = primaryConfig
            .services.securityBatch.research-agent.script;
        };
        security-batch-dependency-health = import ./tests/security-batch-dependency-health.nix {
          pkgs = pkgsLinux;
          runnerScript = ./modules/nixos/security-batch/dependency-health.sh;
          # Drift gate: the package the primary host deploys.
          runnerPackage = primaryConfig
            .services.securityBatch.dependency-health.script;
        };
        signal-expiry = import ./tests/signal-expiry.nix {
          pkgs = pkgsLinux;
          checkScript = pkgsLinux.signal-expiry-check;
        };
      };

    # Disposable copies of a workstation host (scripts/feature-vm.sh;
    # `nix run .#feature-vm -- --help`). Locked down unless `--trusted`: no host
    # key, read-only shares, no guest internet.
    apps.${linuxSystem} =
      let
        memoryRunner = self.nixosConfigurations.dellan.config.services.buildCoordination.runnerPackage;
        featureVm = import ./scripts/feature-vm.nix { pkgs = pkgsLinux; inherit memoryRunner; };
        featureVmHeadful = import ./scripts/feature-vm.nix {
          pkgs = pkgsLinux;
          inherit memoryRunner;
          name = "feature-vm-headful";
          # No `-display none` → QEMU picks gtk/sdl based on $DISPLAY.
          display = "";
        };
      in {
        feature-vm = {
          type = "app";
          program = "${featureVm}/bin/feature-vm";
        };
        feature-vm-headful = {
          type = "app";
          program = "${featureVmHeadful}/bin/feature-vm-headful";
        };
        feature-vm-screencap = {
          type = "app";
          program = "${featureVm.screencap}/bin/feature-vm-screencap";
        };
      };

    # `nix run .#check-signal-expiry` — reports how many days remain before
    # the currently-locked signal-desktop hits its 90-day build expiry and
    # starts refusing to connect. Wired into
    # .github/workflows/update-signal.yml, which bumps nixpkgs when the
    # runway gets short. See overlays/signal-expiry.nix for why this
    # measures nixpkgs staleness instead of repackaging Signal.
    #
    # `add-secret <name>` — one-command wrapper for the agenix-rekey add
    # flow (host-file edit → encrypt → rekey → commit → PR). Deployed on
    # dellan's PATH via environment.systemPackages in profiles/workstation/default.nix;
    # smoke-tested via checks.x86_64-linux.add-secret-smoke.
    packages.${linuxSystem} = {
      check-signal-expiry = pkgsLinux.signal-expiry-check;
      add-secret = import ./home/add-secret.nix { pkgs = pkgsLinux; };
      inherit (pkgsLinux) mcp-server-reddit ha-mcp-unwrapped github-mux;
      # `nix run .#security-static [-- --self-test]` — fast offline security
      # scanners, pinned via flake.lock. CI job `security-static`.
      security-static = pkgsLinux.writeShellApplication {
        name = "security-static";
        runtimeInputs = with pkgsLinux; [
          zizmor actionlint gitleaks shellcheck poutine
          git gnutar coreutils findutils gnugrep
        ];
        text = builtins.readFile ./scripts/security-static.sh;
      };
    };

    # agenix-rekey CLI plumbing. Exposes:
    #   nix run .#agenix -- generate           — bootstrap missing rekeyed copies
    #   nix run .#agenix -- edit <file>.age    — decrypt-edit-re-encrypt with master
    #   nix run .#agenix -- rekey              — regenerate per-host rekeyed copies
    #   nix run .#agenix -- update-masterkeys  — bulk re-encrypt to a new master
    agenix-rekey = agenix-rekey.configure {
      userFlake = self;
      nixosConfigurations = self.nixosConfigurations;
    };
  };
}
