{
  description = "jonathanmoregard's NixOS config";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    home-manager.url = "github:nix-community/home-manager";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";

    agenix.url = "github:ryantm/agenix";
    agenix.inputs.nixpkgs.follows = "nixpkgs";

    # agenix-rekey: extends agenix with a master-identity model so each
    # host's per-pubkey ciphertext is derived automatically from one
    # canonical secret. Removes the per-secret `publicKeys` bookkeeping
    # in secrets/secrets.nix and lets new hosts (test-vm, future
    # laptops) decrypt without re-editing every .age file.
    agenix-rekey.url = "github:oddlama/agenix-rekey";
    agenix-rekey.inputs.nixpkgs.follows = "nixpkgs";

    # Personal CLI tools — own uv2nix flakes, exposed system-wide via
    # `modules/nixos/listen-tools.nix`. Pinned to a tag in production
    # eventually; track main for now.
    tts-tool.url = "github:jonathanmoregard/tts-tool";
    tts-tool.inputs.nixpkgs.follows = "nixpkgs";
    substack-url-tool.url = "github:jonathanmoregard/substack-url-tool";
    substack-url-tool.inputs.nixpkgs.follows = "nixpkgs";
    prose-decorate.url = "github:jonathanmoregard/prose-decorate";
    prose-decorate.inputs.nixpkgs.follows = "nixpkgs";

    # Voquill voice-typing, built by its own flake, on THIS flake's nixpkgs.
    #
    # Voquill's binary and the libraries it loads must come from ONE nixpkgs —
    # the previous setup built it in Voquill's devShell (its own, older pin) and
    # injected this flake's newer libs via LD_LIBRARY_PATH; when the two pins
    # drifted the app died with `GLIBC_2.43 not found`, and a nix GC then
    # removed that glibc entirely (exit 127, ~19k restart loop).
    #
    # That "one nixpkgs" must be THIS one, not Voquill's. A self-consistent
    # closure is necessary but not sufficient: the GPU driver is not in any
    # closure. `/run/opengl-driver` is system-global, built from the nixpkgs
    # below, and GLVND loads its mesa EGL vendor into the app's process at
    # runtime. On Voquill's own (older) pin that load silently finds no usable
    # vendor — EGL client extension string comes back empty, eglInitialize
    # fails, and WebKit treats a missing EGL display as fatal:
    #   Could not create default EGL display: EGL_BAD_PARAMETER. Aborting...
    # The WebKitWebProcess aborts ~3s after start, so the window renders grey
    # and the React frontend never mounts — which also means it never calls
    # `start_key_listener`, so the hotkey is dead and the pill never appears.
    # Measured on tuxedo 2026-11-08: host glibc+GLVND -> EGL ok; Voquill's
    # pinned glibc or GLVND, either one alone -> eglInitialize fails.
    #
    # So any app that touches GL/EGL/Vulkan builds on the host's nixpkgs.
    voquill.url = "github:jonathanmoregard/voquill";
    voquill.inputs.nixpkgs.follows = "nixpkgs";

    # Anthropic ships an official Linux app since 2026-06-30, but not
    # via nixpkgs. `aaddrick/claude-desktop-debian` repackages the
    # upstream Linux app as `.deb`/`.rpm`/AppImage plus a Nix flake
    # with an `overlays.default` exposing `pkgs.claude-desktop` and
    # `pkgs.claude-desktop-fhs`. Tracking `main`; flake.lock pins.
    claude-desktop.url = "github:aaddrick/claude-desktop-debian";
    claude-desktop.inputs.nixpkgs.follows = "nixpkgs";

    # The lockfile pins 0.161.0, above the 0.149.0 apply_patch security floor.
    codex-cli-nix.url = "github:sadjow/codex-cli-nix";

    # aggregator — the personal search index behind
    # `aggregator_search_memory`. Consumed as SOURCE ONLY (`flake = false`)
    # and built here by overlays/aggregator.nix, because the aggregator's
    # own `packages.default` is a stub with an empty dependency list. The
    # rev in the URL below IS the deployed version.
    #
    # TO BUMP IT, EDIT THE REV IN THE URL and then `nix flake lock`, PR,
    # merge, auto-deploy. NOT `nix flake update aggregator-src` — this ref is
    # fully pinned (`github:owner/repo/<rev>`), so re-resolving it yields the
    # same rev and the same narHash, and the command exits 0 having changed
    # nothing. A bump that looks like it ran and did not is worse than one
    # that errors.
    #
    # A bumped rev is NOT gated by the aggregator's own flake checks here:
    # `flake = false` means this repo never evaluates that flake's outputs.
    # Nor does it import the aggregator's home-manager module — every
    # aggregator unit on this host is declared in this repo, and
    # tests/base.nix pins the whole set, so a bump cannot add a unit.
    #
    # The repo is PUBLIC as of 2026-08, so no access token is needed on any
    # of the three surfaces that evaluate this flake (the Actions runner,
    # dellan's user nix, and root's nix — the last being what
    # nixos-deploy.service rebuilds with). This note previously said the
    # opposite and named the token plumbing as a prerequisite; that was the
    # state before the repo was opened up, and it is kept only as the reason
    # no `access-tokens` line appears here.
    #
    # THIS REV IS ALSO THE CACHE'S SCHEMA VERSION, and letting it lag is
    # silent. The rev here is what `aggregator-ingest.timer` runs — the
    # WRITER — and the writer stamps `PRAGMA user_version` on
    # ~/.local/share/aggregator/cache.db every 30 minutes. The READER was,
    # until 2026-08-31, a different build: `.mcp.json` launched
    # `aggregator-mcp` with `uv run --directory ~/Repos/aggregator`, i.e. the
    # live working tree, and the MCP refuses any cache below its own
    # SCHEMA_VERSION. So when this rev fell behind the checkout across a
    # schema bump, the writer kept re-stamping the OLD version and exiting 0,
    # the reader rejected every query, and recall was 100% dead with nothing
    # red anywhere. Measured on 2026-08-30: rev 4cb66f1 was SCHEMA_VERSION =
    # 5 and 34 commits behind a checkout at 6; the cache sat at user_version
    # = 5 and every `aggregator_search_memory` call had been failing
    # unnoticed. Fix is always forward — bump this rev, never teach the
    # reader to accept the older schema. Since 2026-08-31 ~/.claude.json
    # launches the per-user profile's `aggregator-mcp` — this same package —
    # so reader and writer now move together; what still moves only on the
    # first ingest tick after a deploy is the CACHE (see the 9dd36dc note).
    #
    # As of rev 9d4e902 that failure mode is no longer SILENT — it is refused.
    # `migrate()` and `rebuild_all()` will not lower `PRAGMA user_version`;
    # meeting a cache stamped above their own SCHEMA_VERSION they raise
    # `SchemaAheadError` and write nothing, so a lagging rev now fails the
    # ingest unit visibly instead of re-stamping the cache down and exiting 0.
    # The remedy is unchanged and still forward-only (bump this rev); what
    # changed is that neglecting it goes red instead of going quiet. Both revs
    # either side of that bump were SCHEMA_VERSION = 6, so it was not itself a
    # schema move — it carried the refusal, the every-tick `database is
    # locked` fix between the ingest and embed timers, and
    # `aggregator/health/schema_probe.py`, the probe that reports the skew.
    #
    # Bump 9d4e902 -> 9dd36dc (2026-09-05): SCHEMA_VERSION 6 -> 7, so THIS one
    # IS a schema move. The first `aggregator-ingest` tick after the deploy
    # migrates the cache (porter stemming on both FTS5 tables — a rebuild that
    # takes minutes, not seconds); until that tick the schema-7 reader refuses
    # the schema-6 cache, so the hourly health unit and the SessionStart hook
    # will truthfully say "recall is dead" for up to half an hour. To close
    # that window by hand: `systemctl --user start aggregator-ingest.service`.
    # AND THEN RESTART EVERY OPEN CLAUDE CODE SESSION (or its MCP): a session
    # opened before the deploy is still talking to the schema-6
    # `aggregator-mcp` PROCESS it launched, which refuses the migrated
    # schema-7 cache just as hard — while the probe, reading the schema-7
    # reader now on disk, reports FINE and stays silent. A running server
    # keeps the code it was launched with; nothing on this host can see that
    # from outside the session.
    # Also in this rev: `aggregator-mcp` no longer imports the
    # Presidio/spaCy/torch stack at startup (MCP handshake ~2 s instead of
    # 10-57 s — the real cause of the 2026-09-04/05 "recall down" sessions,
    # which overran Claude Code's connect timeout); the
    # `aggregator-schema-probe` console script that
    # modules/nixos/aggregator-schema-health.nix now runs instead of a
    # checkout file; and a daily `aggregator-tag` user timer (LLM topic tags
    # via the `claude` CLI on the unit's PATH — the HM module enables it by
    # default, and its runner fails loudly if `claude` is not a store path).
    #
    # The three uv2nix inputs below were already in flake.lock transitively
    # (tts-tool / substack-url-tool / prose-decorate each pull them); the
    # `follows` lines keep them deduplicated to one copy each.
    # Bump 14086e9 -> 472fb55 (2026-09-09): make GitHub ingest structurally
    # GET-only and reuse gh's keyring credential instead of an expiring PAT.
    # Bump 472fb55 -> 08106b1 (2026-09-11): add an authenticated FastMCP
    # proxy path so deployed MCP children share one model backend.
    # Bump 08106b1 -> 9e99864 (2026-10-01): embeddings move from torch on the
    # CPU to llama-server (Qwen3-Embedding-0.6B Q8_0) on the iGPU, reached over
    # a unix socket. New embedding stamp: a new index is built beside the old
    # fp32 vectors, which stay on disk unused.
    # 2026-10-12: the embedding pipeline is no longer deployed (its backfill
    # pinned ~12 cores for weeks); search answers from FTS5 alone, and the
    # vector tables already in cache.db stay on disk unused.
    # Bump 707855d -> 990afd7 (2026-10-13): embeddings, the reranker and torch
    # are removed from the package (closure 2.3 -> 1.2 GiB); schema v8 drops
    # the vector tables on the first run after the deploy.
    aggregator-src = {
      url = "github:jonathanmoregard/aggregator/71ac7421bc9f116750f7315ee4bf04234211d231";
      flake = false;
    };

    # Source-only MCP servers built by overlays/source-mcp-servers.nix. Same
    # bump rule as aggregator-src: edit the rev, then `nix flake lock`.
    research-agent-src = {
      url = "github:jonathanmoregard/research-agent/27e41543775be5b8019bf3e928ab616b7a4da9bd";
      flake = false;
    };
    # github-mux's server.py and its PEP 723 lock. The served checkout keeps
    # deploying the rest of claude-config; this rev only decides github-mux.
    claude-config-src = {
      url = "github:jonathanmoregard/claude-config/df5692f750c4c1b1e4c44bf64800e02379bb3179";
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

    # microvm.nix — qemu+KVM microvm host module. Tracking `main`
    # because the most recent tagged release (v0.5.0, 2024-04) calls
    # `pkgs.writeReferencesToFile` which has been removed in current
    # nixpkgs. flake.lock pins the exact SHA so the build remains
    # reproducible; bumping via `nix flake update microvm` is a
    # deliberate PR with a re-run vm-microvm lane.
    microvm.url = "github:astro/microvm.nix";
    microvm.inputs.nixpkgs.follows = "nixpkgs";

    # research-agent code read by tests ONLY: the vm-egress-switchover
    # lane (both pins) and vm-microvm's /health field pin (new). The hosts run
    # research-agent-src above (a pin bump is the deploy); these pins only
    # let the lane replay the switchover from the old code to the new.
    # Referencing either from nixosConfigurations would make the host
    # depend on a test pin. Verify with: the tuxedo toplevel drvPath is
    # identical with and without `--override-input research-agent-new`.
    # old: research-agent main HEAD, i.e. what the hosts run and what
    # code^-1 (a revert of the bump) rolls back to. It decays whenever main moves: re-pin to main
    # HEAD and re-run the lane before the merge it gates (§12.6 step 0).
    # new: the egress-broker branch head (research-agent#54), the exact
    # merge candidate at that same run; bump to the merge commit in
    # nixos-B. Revs in the URL, like aggregator-src above: `nix flake
    # update` on a fully pinned ref changes nothing.
    # Unmerged local run:
    #   nix build "path:$PWD#legacyPackages.x86_64-linux.vmLanes.egress-switchover" -L \
    #     --override-input research-agent-new path:<research-agent checkout>
    research-agent-old = {
      url = "github:jonathanmoregard/research-agent/27e41543775be5b8019bf3e928ab616b7a4da9bd";
      flake = false;
    };
    research-agent-new = {
      url = "github:jonathanmoregard/research-agent/44befc2fc514812ffffc73f54b6697e8f3fa2385";
      flake = false;
    };
  };

  outputs = flakeInputs@{ self, nixpkgs, home-manager, agenix, agenix-rekey, microvm,
              tts-tool, substack-url-tool, prose-decorate, claude-desktop, voquill,
              codex-cli-nix,
              aggregator-src, pyproject-nix, uv2nix, pyproject-build-systems,
              research-agent-src, claude-config-src,
              ... }:
  let
    linuxSystem = "x86_64-linux";

    # Pre-built pkgs — overlays + allowUnfree applied here rather than in
    # modules. Required so the per-feature VM checks (tests/*.nix) can
    # reuse the same pkgs: the nixosTest framework injects pkgs
    # externally and that makes `nixpkgs.config` / `nixpkgs.overlays`
    # read-only inside modules.
    #
    # The listen-tools overlay exposes the standalone CLI packages
    # (substack-url-tool, tts-tool) as plain `pkgs.<name>` attributes
    # so modules don't need flake-input specialArgs threading.
    pkgsLinux = import nixpkgs {
      system = linuxSystem;
      config.allowUnfree = true;
      # Required for pkgs.androidenv.composeAndroidPackages — the
      # Android SDK terms of service must be accepted at evaluation
      # time, otherwise the derivation fails with a redirect to
      # `https://developer.android.com/studio/terms`. Consumed by
      # modules/nixos/android-dev.nix. Note: the flag scopes to this
      # whole `pkgsLinux` instance, so any future module that pulls in
      # an androidenv derivation auto-accepts the license. Today only
      # `android-dev.nix` does — if a build-farm host or anything
      # contributor-facing imports androidenv, scope a separate pkgs
      # import without this flag.
      config.android_sdk.accept_license = true;
      overlays = [
        (import ./overlays/beeper.nix)
        (import ./overlays/auphonic-cli.nix)
        (import ./overlays/lumo.nix)
        (import ./overlays/signal-expiry.nix)
        (import ./overlays/sandbox-runtime.nix)
        # `pkgs.dcg` — the destructive-command guard the Claude Code hook
        # stack shells out to. Declarative on purpose: the previous
        # `cargo install` copy was deleted by the Mint → NixOS migration
        # and its absence was silent for months because the consumer
        # failed open. See overlays/dcg.nix.
        (import ./overlays/dcg.nix)
        # `pkgs.prompt-injection-scan` — offline ProtectAI DeBERTa classifier for the
        # ~/.claude injection scans. See overlays/prompt-injection-scan.nix.
        (import ./overlays/prompt-injection-scan.nix)
        # `pkgs.secret-redact` — gitleaks-backed secret redaction for the
        # ~/.claude output hooks and aggregator ingest. See
        # overlays/secret-redact.nix.
        (import ./overlays/secret-redact.nix)
        # `linuxPackages.tuxedo-drivers` builds at all: its Makefile splices
        # $(MAKEFLAGS) into a shell recipe, which nixpkgs' kernel module
        # signing flag no longer survives. See overlays/tuxedo-drivers.nix.
        (import ./overlays/tuxedo-drivers.nix)
        # `pkgs.vscodium` newer than nixpkgs: the GitHub PR review extension
        # needs an editor >= 1.129. See overlays/vscodium.nix.
        (import ./overlays/vscodium.nix)
        # `cinnamon-common` validates tooltip markup before enabling it:
        # CopyQ puts the clipboard on line 2 of its tray tooltip, so any
        # copied '&' or '<' reached Pango unescaped. See
        # overlays/cinnamon-tooltip-markup.nix.
        (import ./overlays/cinnamon-tooltip-markup.nix)
        # `pkgs.meetily-actuallyfree` — local meeting transcription with
        # speaker labels, built from source with Linux meeting detection and
        # an echo-cancelled mic. Started at login by home/meetily.nix. See
        # overlays/meetily-actuallyfree.nix.
        (import ./overlays/meetily-actuallyfree.nix)
        # Native Codex CLI package with prebuilt store paths from the
        # codex-cli Cachix cache.
        codex-cli-nix.overlays.default
        # `pkgs.aggregator` — a real store path for the ingest timer, so
        # modules/nixos/aggregator-ingest-timer.nix needs no flake-input
        # specialArgs threading (same reason the listen-tools tools are
        # exposed as plain attributes below).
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
          voquill = voquill.packages.${linuxSystem}.default;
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

    # The egress-broker switchover replayed end to end (research-agent
    # docs/egress-broker.md §12.5). The only consumer of research-agent-old.
    # Not under `checks`: its eval alone peaks at ~9 GB, and `nix flake
    # check` evaluates every check in one process, which took CI's runner
    # (~16 GB) past its memory (13.7 GB → 24.7 GB measured). CI's
    # vm-minimal (egress-switchover) job builds it from here:
    #   nix build .#legacyPackages.x86_64-linux.vmLanes.egress-switchover -L
    # (decided 2026-12-03; `nix flake check` does not evaluate legacyPackages).
    legacyPackages.${linuxSystem}.vmLanes.egress-switchover = import ./tests/egress-switchover.nix {
      pkgs = pkgsLinux;
      inputs = {
        inherit microvm;
        researchAgentOld = flakeInputs.research-agent-old;
        researchAgentNew = flakeInputs.research-agent-new;
        # The production overlay's inputs: the lane builds each code
        # pin's research-agent-mcp with overlays/source-mcp-servers.nix.
        inherit (flakeInputs) pyproject-nix uv2nix pyproject-build-systems claude-config-src;
      };
    };

    # VM-based e2e tests, one per feature area. Run any single lane:
    #   nix build .#checks.x86_64-linux.vm-base -L
    # Or all five via `nix flake check`.
    #
    # Adding a lane: drop a new ./tests/<feature>.nix that imports
    # ./lib/common.nix and wire it here. No aggregate — CI's matrix
    # fan-out (.github/workflows/ci.yml) enumerates the lanes.
    checks.${linuxSystem} =
      let
        mkLaneWith = extra: path: import path {
          pkgs = pkgsLinux;
          inputs = {
            inherit nixpkgs home-manager agenix agenix-rekey microvm;
            # What the full-host lanes boot: tests/lib/workstation-vm.nix.
            workstation = {
              host = primaryHost;
              modules = workstationModules;
            };
          } // extra;
        };
        mkLane = mkLaneWith { };
      in {
        vm-base = mkLane ./tests/base.nix;
        vm-auto-deploy  = mkLane ./tests/auto-deploy.nix;
        vm-camera-relay = mkLane ./tests/camera-relay.nix;
        vm-desktop      = mkLane ./tests/desktop.nix;
        vm-keyring      = mkLane ./tests/keyring.nix;
        vm-kitty        = mkLane ./tests/kitty.nix;
        vm-claude-pane  = mkLane ./tests/claude-pane.nix;
        vm-autodoro     = mkLane ./tests/autodoro.nix;
        # research-agent-new: read at eval time only, to pin the fake
        # scraper's /health field names to the real scraper's.
        vm-microvm      = mkLaneWith { researchAgentNew = flakeInputs.research-agent-new; } ./tests/microvm.nix;
        vm-listen-tools = mkLane ./tests/listen-tools.nix;
        vm-android-dev  = mkLane ./tests/android-dev.nix;
        vm-claude-egress = mkLane ./tests/claude-egress.nix;
        vm-coderabbit-broker = mkLane ./tests/coderabbit-broker-vm.nix;
        vm-nix-gc       = mkLane ./tests/nix-gc.nix;
        vm-claude-settings-sync = mkLane ./tests/claude-settings-sync.nix;
        vm-claude-mcp-import = mkLane ./tests/claude-mcp-import.nix;
        vm-security-batch = mkLane ./tests/security-batch.nix;
        vm-sandbox-seccomp = mkLane ./tests/sandbox-seccomp.nix;
        # In ci.yml's vm-minimal matrix. Gates credential handling and the
        # sudo password rule.
        vm-klaffat-infra = mkLane ./tests/klaffat-infra.nix;

        # Not a VM lane: an eval-time assertion, because that is when the
        # fault would land. dellan is the machine holding the root-only
        # klaffat provisioning credentials, and jonathan's sudo password
        # is the single gate in front of them — so a published default
        # like profiles/base.nix' old `initialPassword = "changeme"` must
        # never apply to this host again. Throwaway hosts (hosts/vm,
        # tests/lib/common.nix, feature-vm) keep theirs and are not
        # covered here. `throwIf` rather than a NixOS `assertions` entry:
        # `virtualisation.vmVariant` re-evaluates the host config through
        # `extendModules`, and feature-vm.nix legitimately sets
        # `initialPassword = "featurevm"` in it.
        dellan-initial-password-null =
          let
            ip = self.nixosConfigurations.dellan.config.users.users.jonathan.initialPassword;
          in
          nixpkgs.lib.throwIf (ip != null) ''
            hosts/dellan: users.users.jonathan.initialPassword is ${builtins.toJSON ip}, must be null.
            dellan holds the root-only klaffat provisioning secrets and jonathan's sudo
            password is the only gate in front of them; a literal in the config is a
            world-readable /nix/store fact. Set a real password with `passwd`, or supply
            `hashedPasswordFile` — do not put a plaintext default back in profiles/base.nix.
          ''
            (pkgsLinux.runCommand "dellan-initial-password-null" { } "touch $out");
        # Not a VM lane: modules/nixos/claude-mcp-policy.nix's eval checks, and
        # the importer run on the primary host's generated list. Seconds.
        claude-mcp-policy = import ./tests/claude-mcp-policy {
          pkgs = pkgsLinux;
          hostConfig = primaryConfig;
        };
        # Not a VM lane: the egress-broker switchover's host units
        # (research-broker.nix, research-vm-roll.nix) evaluated with a fake
        # pin, key-rotation triggers asserted. Seconds.
        research-egress-units = import ./tests/research-egress-units {
          inherit nixpkgs;
          pkgs = pkgsLinux;
        };
        # Not a VM lane: the CodeRabbit nudge broker's tool (owner, open PR,
        # CodeRabbit's live review status, key scrubbing), called through an
        # MCP client against a mocked CodeRabbit REST API
        # (modules/nixos/coderabbit-broker). Seconds. The socket service and
        # key isolation are vm-coderabbit-broker's.
        coderabbit-broker = pkgsLinux.runCommand "coderabbit-broker-unit" {
          nativeBuildInputs = [ (pkgsLinux.python3.withPackages (ps: [ ps.mcp ps.httpx ps.respx ])) ];
        } ''
          CODERABBIT_BROKER_SRC=${./modules/nixos/coderabbit-broker/server.py} \
            python3 ${./tests/coderabbit-broker/test_broker.py} -v
          touch $out
        '';
        # Not a VM lane: runtime-invocation harness for the feature-vm
        # launcher (locked-by-default sandbox invariants). Seconds.
        feature-vm-ctl = import ./tests/feature-vm-ctl.nix { pkgs = pkgsLinux; };
        feature-vm-research-source =
          let
            launcher = self.apps.${linuxSystem}.feature-vm.program;
          in
          pkgsLinux.runCommand "feature-vm-research-source" { } (import ./lib/script.nix ./feature-vm-research-source.sh {
            launcher = launcher;
          });
        # Not a VM lane: privacy invariant. The cache is public, so no host
        # may push every local build (a private flake's outputs would be
        # published). CI's push:main run is the only cache writer; it
        # already holds every deployed closure. Pure eval; instant.
        no-global-cache-push =
          let
            hooks = nixpkgs.lib.mapAttrs (_: h: h.config.nix.settings.post-build-hook or null)
              { inherit (self.nixosConfigurations) dellan tuxedo; };
            offenders = nixpkgs.lib.filterAttrs (_: v: v != null && v != "") hooks;
          in
          nixpkgs.lib.throwIf (offenders != { }) ''
            nix.settings.post-build-hook is set on ${builtins.concatStringsSep ", " (builtins.attrNames offenders)}.
            A global post-build-hook pushes EVERY local build to the public cachix cache,
            including private flakes (Klaffat). CI's push:main run is the
            only cache writer.
          ''
            (pkgsLinux.runCommand "no-global-cache-push" { } "touch $out");
        # Not a VM lane: host-telemetry runtime harness
        # (modules/nixos/ai-throttle.nix) — fake sysfs, cgroup and proc trees.
        # Seconds.
        ai-throttle = import ./tests/ai-throttle.nix { pkgs = pkgsLinux; };
        # Not a VM lane: the cache-publisher gates (scripts/cache-publisher.py)
        # against a stubbed GitHub/nix/cachix world. Every gate fails closed.
        cache-publisher-unit = pkgsLinux.runCommand "cache-publisher-unit" {
          nativeBuildInputs = [ pkgsLinux.python3 pkgsLinux.nix ];
        } (import ./lib/script.nix ./cache-publisher-unit.sh {
          cache_publisher_py = ./scripts/cache-publisher.py;
          test_publisher_py = ./tests/cache-publisher/test_publisher.py;
        });
        vm-cache-publisher = mkLane ./tests/cache-publisher.nix;
        # Not a VM lane: fail-closed contract harness for the merged-or-
        # inactive worktree sweeper (home/worktree-sweep-script.nix). Builds
        # a fixture bare repo + worktrees with real git, stubs gh, and
        # asserts every keep/delete predicate — destructive automation
        # ships only behind this. Cheap runCommand; seconds.
        worktree-sweep = import ./tests/worktree-sweep.nix {
          pkgs = pkgsLinux;
          sweepScript = import ./home/worktree-sweep-script.nix { pkgs = pkgsLinux; };
          # Drift gate: the harness asserts the deployed user unit execs
          # exactly the derivation under test.
          deployedExecStart = primaryConfig
            .home-manager.users.jonathan
            .systemd.user.services.worktree-sweep.Service.ExecStart;
        };
        # Not a VM lane: fail-closed contract harness for the stale Cargo
        # target sweeper (home/cargo-target-sweep-script.nix). Builds
        # fixture target dirs — genuine, fresh, lock-held, manifest-less,
        # and a decoy merely named `target` — and asserts every keep/delete
        # predicate. Destructive automation ships only behind this.
        # Cheap runCommand; seconds.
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
        # Not a VM lane: runtime-invocation harness for the kitty
        # session save/restore scripts (home/kitty.nix) — single-line
        # session stub, pane-0 notice delivery, grid dispatch against
        # kitty-internal windows, and snapshot rotation/collapse
        # arithmetic. Boots nothing; seconds. The VM lane vm-kitty
        # still owns the real-X topology proof.
        kitty-scripts = import ./tests/kitty-scripts.nix {
          pkgs = pkgsLinux;
          # Drift gate: exercises the packages the primary host installs.
          hmPackages = primaryConfig
            .home-manager.users.jonathan.home.packages;
          # The rc pair the primary host really deploys — omz, p10k, autosuggest,
          # syntax-highlighting and `_claude_slice`, in that order.
          # The restored-claude launcher sources this file from a
          # NON-interactive zsh, so phase L drives it rather than a
          # synthetic stand-in; a rc change that stops defining
          # `_claude_slice` in that shell fails the lane instead of
          # silently un-confining every restored Claude Code pane.
          deployedZshrc = primaryConfig
            .home-manager.users.jonathan.home.file."./.zshrc".source;
          # Read by EVERY zsh, interactive or not, and where ZSH /
          # ZSH_CACHE_DIR / the PATH the launcher resolves `claude` on
          # come from — so the rc above only behaves like the deployed
          # one with it in place.
          deployedZshenv = primaryConfig
            .home-manager.users.jonathan.home.file."./.zshenv".source;
        };
        # Not a VM lane: runtime-invocation harness for the rust-analyzer
        # devShell wrapper (home/rust-analyzer-devshell.nix) — flake walk-up,
        # the two degrade routes that keep the editor's language server
        # alive, and the LSP-stdout-vs-shellHook split that the whole
        # approach stands on. Boots nothing; seconds.
        rust-analyzer-devshell = import ./tests/rust-analyzer-devshell.nix {
          pkgs = pkgsLinux;
          raDevshell = import ./home/rust-analyzer-devshell.nix { pkgs = pkgsLinux; };
          # Drift gate: the server path the primary host really declares,
          # read for the server path the editor will spawn.
          #
          # Read from the OPTION, not from a deployed settings.json in the
          # store. Since home/vscodium.nix moved to `mutableUserSettings`
          # there is no single deployed settings.json to read: the live file
          # is assembled at activation from this declared set plus whatever
          # the user has added through the Settings UI. The declared set is
          # the half this check is about, and reading the option keeps the
          # gate independent of how that set happens to be exported to disk.
          deployedSettings =
            pkgsLinux.writeText "deployed-vscodium-settings.json"
              (builtins.toJSON (
                primaryConfig
                  .home-manager.users.jonathan
                  .programs.vscodium.profiles.default.userSettings
              ));
        };
        # Not a VM lane: behavioural harness for the VSCodium settings drift
        # recorder/reporter (home/vscodium-drift-tool.nix) — what the merge
        # preserves, what it reverts, that the live file is never moved or
        # rewritten, and that a live-only security key escalates apart from
        # the cosmetic promotion queue. Boots nothing; seconds.
        #
        # The vm-base lane drives the same tool through a real home-manager
        # activation; this drives the cases that lane cannot reach cheaply.
        vscodium-drift-tool = import ./tests/vscodium-drift-tool.nix {
          pkgs = pkgsLinux;
          # The derivation both call sites import, so the `python3 -I`
          # wrapper and the json5 in its closure are under test too.
          driftTool = import ./home/vscodium-drift-tool.nix { pkgs = pkgsLinux; };
        };
        # Not a VM lane: eval-time guard that no age.secret re-declares a
        # credential whose real home is elsewhere (see the test's header for
        # why this is not a VM assertion). Pure eval; instant.
        secrets-no-dead-credentials = import ./tests/secrets-no-dead-credentials.nix {
          pkgs = pkgsLinux;
          declaredSecrets = builtins.attrNames
            primaryConfig.age.secrets;
        };
        # Not a VM lane: runs the `offline-ai` wrapper and library server
        # tuxedo deploys against a stub model server and a fixture archive —
        # tool results reach the model, reads outside the allowed roots are
        # refused, library search works end to end, the answer reaches stdout.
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
        # Not a VM lane: runs the weekly smoke script against fake offline-ai /
        # xprintidle / notify-send / nix-memory-run binaries — gates, verdicts,
        # toast, cleanup. The real model is never loaded by a check.
        offline-ai-smoke = import ./tests/offline-ai-smoke.nix {
          pkgs = pkgsLinux;
          smoke = self.nixosConfigurations.tuxedo.config.system.build.offline-ai-smoke;
        };
        # Not a VM lane: runs the local-stt router with the exact command
        # tuxedo's unit starts, against two stub whisper servers — English
        # stays on the general model, detected Swedish is re-transcribed by
        # the Swedish one, a model that is down degrades or errors visibly,
        # and the record-start ping holds the performance profile once and
        # leaves ai-throttle's hint (fake powerprofilesctl).
        local-stt = import ./tests/local-stt.nix {
          pkgs = pkgsLinux;
          routerCommand = self.nixosConfigurations.tuxedo.config
            .systemd.user.services.local-stt.serviceConfig.ExecStart;
        };
        # Not a VM lane: runtime-invocation harness for `add-secret`
        # (home/add-secret.nix). Exercises name validation, worktree
        # preflight, dup-refuse, happy-path insertion, and KEY=VALUE
        # stripping under TEST_MODE=1 (which skips the network / eval /
        # gh steps that a nix sandbox can't run). Drift-gated: pulls
        # the add-secret derivation out of the primary host's
        # environment.systemPackages and asserts its store path equals
        # the one we smoke. If profiles/workstation swaps it for anything else,
        # the check fails.
        # See tests/add-secret-smoke.nix for what is NOT covered here.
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
        # Not a VM lane: request-handling harness for the GitHub App key
        # broker's two socket programs — strict request grammar, the owner
        # restriction and the MCP flag allowlist — against a fake GitHub
        # that verifies the JWT. vm-base owns sockets, key mode and the
        # real MCP server. Seconds.
        github-app-broker = import ./tests/github-app-broker.nix { pkgs = pkgsLinux; };
        # Not a VM lane: scenario harness for mint-gh-token, the jonathan-side
        # GitHub App token refresher, against a fake key broker socket.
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
        # Not a VM lane: runtime-invocation harness for the Signal build-
        # expiry probe (overlays/signal-expiry.nix). Drives the deployed
        # `check-signal-expiry` via its `--asar` form against crafted
        # app.asar fixtures — pins max-selection over the zero decoys,
        # "expired still measures", and "unreadable fails loud". Cheap
        # runCommand; seconds.
        # Not a VM lane: drives the built `prompt-injection-scan` (real
        # model, offline) over benign tool-argument text and injection
        # payloads, incl. one buried past the model's 512-token window.
        prompt-injection-scan = import ./tests/prompt-injection-scan.nix {
          pkgs = pkgsLinux;
        };
        # Not a VM lane: drives the built `secret-redact` (its pinned gitleaks
        # and rules) through every gitleaks quirk it handles, the fail-closed
        # exits, and the redaction contract. Seconds.
        secret-redact = import ./tests/secret-redact.nix {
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
        # Not a VM lane: the nightly dependency-health check
        # (modules/nixos/security-batch/dependency-health.sh) against a fake
        # gh — alerts, stale/red Dependabot PRs, failed scheduled runs,
        # alerts disabled, loud tool errors, summary limits.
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

    # Feature-VM flake apps — a disposable copy of a workstation host
    # (scripts/feature-vm.sh; `nix run .#feature-vm -- --help`).
    #
    #   nix run .#feature-vm -- up                — boot in the background
    #   nix run .#feature-vm -- run 'systemctl …' — command in the VM
    #   nix run .#feature-vm -- apply [mod.nix]   — activate edited config
    #   nix run .#feature-vm -- reset | down
    #   nix run .#feature-vm                      — foreground boot
    #   nix run .#feature-vm-headful              — foreground, GTK window
    #   nix run .#feature-vm-screencap -- <qmp-sock> <out.png>
    #
    # Locked down unless `--trusted`: no host key, read-only shares, no
    # guest internet. `--host tuxedo` boots another host's config.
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

    # `nix run .#update-beeper` — rewrites overlays/beeper.nix to the latest
    # upstream Beeper release. Wired into .github/workflows/update-beeper.yml.
    #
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
      update-beeper = pkgsLinux.beeper-update;
      check-signal-expiry = pkgsLinux.signal-expiry-check;
      add-secret = import ./home/add-secret.nix { pkgs = pkgsLinux; };
      inherit (pkgsLinux) mcp-server-reddit ha-mcp-unwrapped github-mux;
      # `nix run .#meetily-actuallyfree-smoke` — Meetily end-to-end check
      # (detection → consent prompt → recording) in a throwaway profile.
      inherit (pkgsLinux) meetily-actuallyfree meetily-actuallyfree-smoke;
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
