# offline-ai: a local assistant for when the internet is down. One user unit
# per model running llama-server (`models`), a kiwix-serve library over the
# survival corpus's ZIM archives (http://127.0.0.1:8718, also the assistant's
# search), and the `offline-ai` CLI (scripts/offline-ai.py), which loads them on
# demand, gives the model read-only lookup tools, and only proposes commands.
#
# Offline-AI mode stops the running units in evictSystem/evictUser, loads a
# model and the library, and on exit restarts exactly the units it stopped.
#
# The weights live under ~/.local/share/llm-models, not in the store, which
# would copy them into every closure and VM test. ConditionPathExists keeps a
# unit inert until its model is fetched (the `fetch` field says how).
{ config, lib, pkgs, ... }:
let
  home = config.users.users.jonathan.home;
  modelsDir = "${home}/.local/share/llm-models";
  gib = 1024 * 1024 * 1024;
  port = 8717;
  models = {
    small = {
      unit = "offline-ai-llm.service";
      model = "${modelsDir}/qwen3.6-35b-a3b-mtp/Qwen3.6-35B-A3B-UD-Q4_K_M.gguf";
      reservation = "offline-ai";
      # Weights (pinned in GTT on the iGPU), 64k context and compute buffers.
      bytes = 24 * gib;
      # -np 1: one slot, so the whole context belongs to the one conversation.
      # -ngl 99 puts every layer on the iGPU, whose GTT window this model fits;
      # --spec-type draft-mtp drafts with its multi-token-prediction head.
      # -t 8: more threads are no faster and starve the desktop.
      # --reasoning-budget: unbounded, this thinking model can spend the whole
      # context thinking and leave nothing for the answer.
      flags = "-ngl 99 -t 8 -c 65536 -np 1 --jinja -fa on --spec-type draft-mtp --reasoning-budget 8192";
      about = "Qwen3.6-35B-A3B, 23 GB, on the iGPU, 64k context: the one to use";
      fetch = "nix shell nixpkgs#python3Packages.huggingface-hub -c hf download unsloth/Qwen3.6-35B-A3B-GGUF --include 'Qwen3.6-35B-A3B-UD-Q4_K_M.gguf' --local-dir ~/.local/share/llm-models/qwen3.6-35b-a3b-mtp (23 GB)";
    };
    coder = {
      unit = "offline-ai-llm-coder.service";
      # Four parts; llama-server takes the first and finds the rest.
      model = "${modelsDir}/qwen3-coder-next/Qwen3-Coder-Next-Q4_K_M/Qwen3-Coder-Next-Q4_K_M-00001-of-00004.gguf";
      reservation = "offline-ai-coder";
      # Weights in RAM (-ngl 0: too big for the iGPU), 32k context and compute
      # buffers.
      bytes = 48 * gib;
      flags = "-ngl 0 -t 8 -c 32768 -np 1 --jinja -fa on";
      about = "Qwen3-Coder-Next, 46 GB, CPU-only (about 12 tok/s), 32k context: the fallback when the small one stumbles";
      fetch = "nix shell nixpkgs#python3Packages.huggingface-hub -c hf download Qwen/Qwen3-Coder-Next-GGUF --include 'Qwen3-Coder-Next-Q4_K_M/*' --local-dir ~/.local/share/llm-models/qwen3-coder-next (46 GB)";
    };
  };
  defaultModel = "small";
  default = models.${defaultModel};
  reservationUnit = m: "memory-reserve-${m.reservation}.service";
  # A model's marker exists while it is loaded. The units that gave way refuse
  # to start while any marker does, so a deploy or a timer cannot bring them
  # back; restore() runs after the reservation ends, so it still can.
  markerOf = m: "/run/memory-reserve/${m.reservation}";
  markers = map markerOf (lib.attrValues models);
  # A file, because JSON inlined in the wrapper is a quoted string shellcheck
  # refuses (SC2089).
  modelsFile = pkgs.writeText "offline-ai-models.json" (builtins.toJSON (lib.mapAttrs (_: m: {
    inherit (m) unit model about fetch;
    reservation = reservationUnit m;
    marker = markerOf m;
  }) models));
  libraryPort = 8718;
  libraryUnit = "offline-ai-library.service";
  corpus = "${home}/Repos/survival-corpus/corpus";

  # Gives way while a model is loaded; all of it needs the network or only
  # matters online. Timers come before their services, so nothing restarts a
  # service while it is stopped. The services also carry
  # ConditionPathExists=!<marker> (gated*Services), because
  # `nixos-rebuild switch` restarts enabled units it finds stopped.
  evictSystem = [
    "research-agent-healthcheck.timer"
    "scraper-healthcheck.timer"
    "microvm@research-agent.service"
    "microvm@scraper.service"
  ];
  evictUser = [
    "aggregator-ingest.timer"
    "router-ingestor-scan.timer"
    "router-ingestor.service"
    # local-stt.nix: the router first, then the models behind it.
    "local-stt.service"
    "local-stt-general.service"
    "local-stt-general-short.service"
    "local-stt-swedish.service"
  ];
  # The services behind evictUser (for a timer, the service it starts). These
  # are home-manager units, so the condition goes in a drop-in, which appends to
  # any ConditionPathExists= the unit already has.
  gatedUserServices = [
    "aggregator-ingest.service"
    "router-ingestor.service"
    "router-ingestor-scan.service"
    "local-stt.service"
    "local-stt-general.service"
    "local-stt-general-short.service"
    "local-stt-swedish.service"
  ];
  gatedSystemServices = [ "microvm@research-agent" "microvm@scraper" ];

  # label=directory. The manuals come from this system's own closure, so they
  # describe the installed versions.
  collections = lib.concatStringsSep ":" [
    "survival=${corpus}/jonathan"
    "survival-more=${corpus}/supplementary"
    "nixos-manual=${config.system.build.manual.manualHTML}/share/doc/nixos"
    "nix-manual=${config.nix.package.doc}/share/doc/nix/manual"
    "nixpkgs-manual=${pkgs.nixpkgs-manual}/share/doc/nixpkgs"
    "home-manager-manual=/etc/profiles/per-user/jonathan/share/doc/home-manager"
  ];

  # kiwix-serve exits on the first archive it cannot open, so each one is
  # checked first and a bad one (a half-downloaded file) is skipped.
  libraryServe = pkgs.writeShellApplication {
    name = "offline-ai-library-serve";
    runtimeInputs = [ pkgs.kiwix-tools pkgs.zim-tools pkgs.coreutils ];
    text = import ../../lib/script.nix ./offline-ai-library-serve.sh {
      corpus = corpus;
      libraryPort = toString libraryPort;
    };
  };

  libraryFetch = pkgs.writeShellApplication {
    name = "offline-ai-library-fetch";
    runtimeInputs = [ (pkgs.python3.withPackages (ps: [ ps.pyyaml ])) ];
    text = import ../../lib/script.nix ./offline-ai-library-fetch.sh {
      home = home;
      corpus = corpus;
      offline_ai_library_fetch_py = ../../scripts/offline-ai-library-fetch.py;
    };
  };

  # Every setting is a default the environment may override; the check in
  # tests/offline-ai.nix points the same wrapper at a stub server.
  offlineAi = pkgs.writeShellApplication {
    name = "offline-ai";
    runtimeInputs = [
      pkgs.python3
      pkgs.poppler-utils
      pkgs.systemd
      pkgs.coreutils
      pkgs.findutils
      pkgs.procps
      pkgs.iproute2
      pkgs.man-db
      libraryFetch
    ];
    text = import ../../lib/script.nix ./offline-ai.sh {
      port = toString port;
      unit = default.unit;
      model = default.model;
      hostName = config.networking.hostName;
      optionsJSON = config.system.build.manual.optionsJSON;
      collections = collections;
      libraryPort = toString libraryPort;
      libraryUnit = libraryUnit;
      markerOf = markerOf default;
      reservationUnit = reservationUnit default;
      modelsFile = modelsFile;
      defaultModel = defaultModel;
      evictSystem = lib.concatStringsSep " " evictSystem;
      evictUser = lib.concatStringsSep " " evictUser;
      offline_ai_py = ../../scripts/offline-ai.py;
    };
  };

  # Everything it calls comes from PATH, so tests/offline-ai-smoke.nix can
  # substitute fakes.
  smoke = pkgs.writeShellApplication {
    name = "offline-ai-smoke";
    runtimeInputs = [
      pkgs.python3
      pkgs.coreutils
      pkgs.systemd
      pkgs.xprintidle
      pkgs.libnotify
      offlineAi
      config.services.buildCoordination.runnerPackage
    ];
    text = import ../../lib/script.nix ./offline-ai-smoke.sh {
      unit = default.unit;
      models = lib.concatMapStringsSep " " (m: m.unit) (lib.attrValues models);
      offline_ai_smoke_py = ../../scripts/offline-ai-smoke.py;
    };
  };
in
{
  environment.systemPackages = [ offlineAi libraryFetch ];
  system.build.offline-ai = offlineAi;
  system.build.offline-ai-smoke = smoke;
  system.build.offline-ai-library-serve = libraryServe;
  system.build.offline-ai-library-fetch = libraryFetch;

  # The CLI reads the home-manager option reference and manual from the user
  # profile.
  home-manager.users.jonathan.manual.json.enable = true;
  home-manager.users.jonathan.manual.html.enable = true;

  # Builds shrink to what the reservation leaves (memory-pressure.nix), so they
  # cannot evict the model.
  services.memoryPressure.reservations =
    lib.mapAttrs' (_: m: lib.nameValuePair m.reservation m.bytes) models;

  systemd.user.services = lib.mapAttrs' (name: m: let
    others = map (o: o.unit) (lib.attrValues (lib.filterAttrs (other: _: other != name) models));
  in lib.nameValuePair (lib.removeSuffix ".service" m.unit) {
    description = "offline-ai local model server (llama.cpp, the ${name} model)";
    unitConfig.ConditionPathExists = m.model;
    # Never two models loaded, enforced below the CLI. Conflicts= alone orders
    # nothing, so a by-hand start of the other unit could run both; After= in
    # both directions orders the stop job before the start job
    # (systemd.unit(5)).
    conflicts = others;
    after = others;
    serviceConfig = {
      # "-": a failed build-cap change must not keep the assistant from
      # answering. ExecStopPost also runs after a crash or a failed start, so
      # the reservation never outlives the model.
      ExecStartPre = "-${pkgs.systemd}/bin/systemctl start ${reservationUnit m}";
      ExecStopPost = "-${pkgs.systemd}/bin/systemctl stop ${reservationUnit m}";
      ExecStart = "${pkgs.llama-cpp-vulkan}/bin/llama-server -m ${m.model} ${m.flags} --host 127.0.0.1 --port ${toString port}";
      # The server's threads spin waiting on each other, so one stolen core
      # stalls every token. The cpu controller is delegated to the user manager,
      # so the weight counts against every app scope; nice only ranks inside one
      # cgroup.
      CPUWeight = 1000;
      Restart = "no";
    };
  }) models // {
    offline-ai-library = {
      description = "offline-ai reference library (kiwix-serve)";
      serviceConfig = {
        ExecStart = "${libraryServe}/bin/offline-ai-library-serve";
        Restart = "no";
      };
    };

    # xprintidle needs the X server and notify-send the session bus.
    offline-ai-smoke = {
      description = "offline-ai weekly smoke test (loads the model, asks one question)";
      unitConfig.ConditionPathExists = default.model;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${smoke}/bin/offline-ai-smoke";
        # 2 h idle wait + 1 h lock wait + 10 min run + 15 min down, with margin. The
        # script records an abort if this still runs out.
        TimeoutStartSec = "4h";
        # On stop the CLI leaves offline mode (restarting what it evicted); let it.
        TimeoutStopSec = "15min";
        Environment = [
          "DISPLAY=:0"
          "DBUS_SESSION_BUS_ADDRESS=unix:path=%t/bus"
        ];
      };
    };
  };

  home-manager.users.jonathan.xdg.configFile = lib.listToAttrs (map (unit:
    lib.nameValuePair "systemd/user/${unit}.d/offline-ai.conf" {
      text = "[Unit]\n" + lib.concatMapStrings (marker: "ConditionPathExists=!${marker}\n") markers;
    }) gatedUserServices);
  systemd.services = lib.genAttrs gatedSystemServices (_: {
    # A list, so it joins the template's own ConditionPathExists instead of
    # replacing it (the instance units are drop-ins over microvm@.service).
    unitConfig.ConditionPathExists = map (marker: "!${marker}") markers;
  });

  # The CLI runs as jonathan and must stop and start the system units that give
  # way to the model, and nothing else: only these units, only start/stop.
  security.polkit.extraConfig = ''
    polkit.addRule(function (action, subject) {
      if (action.id == "org.freedesktop.systemd1.manage-units" &&
          subject.user == "jonathan" &&
          ${builtins.toJSON evictSystem}.indexOf(action.lookup("unit")) >= 0 &&
          ["start", "stop"].indexOf(action.lookup("verb")) >= 0) {
        return polkit.Result.YES;
      }
    });
  '';

  systemd.user.timers.offline-ai-smoke = {
    description = "offline-ai weekly smoke test, nightly opportunity";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:33:00";
      RandomizedDelaySec = "20min";
      Persistent = true;
    };
  };
}
