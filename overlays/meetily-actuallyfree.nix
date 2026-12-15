# Meetily-ActuallyFree (MIT) built from source, Linux-enabled.
# https://github.com/TylerBuza/Meetily-ActuallyFree — a Meetily fork with
# on-device speaker labels (pyannote segmentation + WeSpeaker, optional
# Nemotron), voice profiles and meeting detection. Its releases are
# Windows/macOS only, so this builds it from source.
#
# src = our fork, jonathanmoregard/Meetily-ActuallyFree, branch
# linux-nixos-hooks: the upstream fork's open PR #22 head (native
# PipeWire/PulseAudio capture, rebased onto fork 0.2.23 / 613f375) plus our
# Linux work, which lives in our fork (and goes upstream from there), not as
# a patch here:
#   - Linux meeting detection from PipeWire mic holders (pw-dump), with
#     browser meetings recognised by X11 window title, a 10 s start dwell
#     and a 10 s end grace;
#   - a Linux consent notification, "<App> meeting detected — Transcribe
#     this meeting?" with Start recording / Skip; nothing records without
#     Start (unless the explicit Labs automation is on);
#   - any extra ggml-<name>.bin in the models dir is selectable, so KBLab
#     kb-whisper can be used under its own name;
#   - lifecycle hooks: hooks.json in the data folder runs commands on
#     meeting detected/ended and recording started/stopped (the fork's
#     docs/HOOKS.md). home/meetily.nix uses them for OBS video.
#
# Vulkan runs whisper.cpp on the tuxedo's AMD iGPU (no CUDA here).
final: prev:
let
  inherit (prev) lib;
  rustTarget = prev.stdenv.hostPlatform.rust.rustcTarget;

  meetily-actuallyfree-unwrapped = prev.rustPlatform.buildRustPackage (finalAttrs: {
    pname = "meetily-actuallyfree";
    version = "0.2.23-unstable-2026-11-20";

    src = prev.fetchFromGitHub {
      owner = "jonathanmoregard";
      repo = "Meetily-ActuallyFree";
      # Branch linux-nixos-hooks.
      rev = "599e30379c3425756a4f3ee26870942d5d37b9c4";
      hash = "sha256-To1l7EOW4yx8w9NDcMwMF22G6SIr1g+PlLwM/VcA1LY="; # pragma: allowlist secret
    };

    cargoHash = "sha256-1WzfoW+xu8wWc2rIFhAWc3qtbkX3QIzJXYP/L6mTtDs="; # pragma: allowlist secret

    pnpmRoot = "frontend";
    pnpmDeps = prev.fetchPnpmDeps {
      inherit (finalAttrs) pname version src;
      sourceRoot = "${finalAttrs.src.name}/frontend";
      pnpm = prev.pnpm_10;
      fetcherVersion = 3;
      hash = "sha256-QDvnEBtr1R+v553RoG9aahVFfcZ035sOx0HDDoMZEOc="; # pragma: allowlist secret
    };

    # cargo-tauri.hook runs `cargo tauri build` from here (it finds
    # src-tauri/ below), which also runs the Next.js build.
    buildAndTestSubdir = "frontend";
    buildFeatures = [ "vulkan" ];

    nativeBuildInputs = with prev; [
      cargo-tauri.hook
      pnpmConfigHook
      pnpm_10
      nodejs
      jq
      pkg-config
      cmake
      shaderc
      wrapGAppsHook3
      writableTmpDirAsHomeHook
      rustPlatform.bindgenHook
    ];

    buildInputs = with prev; [
      webkitgtk_4_1
      gtk3
      glib
      glib-networking
      libsoup_3
      openssl
      alsa-lib
      libpulseaudio
      libayatana-appindicator
      vulkan-loader
      vulkan-headers
      onnxruntime
      dbus
      # The meeting view plays recordings in the webview (AudioPlayerBar).
      gst_all_1.gstreamer
      gst_all_1.gst-plugins-base
      gst_all_1.gst-plugins-good
      gst_all_1.gst-libav
    ];

    # cmake only serves the whisper.cpp / llama.cpp build scripts.
    dontUseCmakeConfigure = true;

    env = {
      ORT_LIB_LOCATION = "${lib.getLib prev.onnxruntime}/lib";
      ORT_PREFER_DYNAMIC_LINK = "1";
      NEXT_TELEMETRY_DISABLED = "1";
    };

    postPatch = ''
      # No self-update from a read-only store path, and no updater artefacts
      # (they need the fork's signing key).
      jq '.bundle.createUpdaterArtifacts = false | .plugins.updater.endpoints = []' \
        frontend/src-tauri/tauri.conf.json > tauri.conf.json.new
      mv tauri.conf.json.new frontend/src-tauri/tauri.conf.json
    '';

    preBuild = ''
      # ggml's Vulkan shader generator drops a shader whose compile fails and
      # still exits 0, so a busy builder links a binary missing them (PR CI:
      # 471 undefined matmul_* symbols). Retry, and fail loudly instead.
      ${prev.python3.interpreter} -I ${./meetily-actuallyfree/vulkan-shaders-gen-fail-loud.py} \
        "$NIX_BUILD_TOP/$(stripHash "$cargoDeps")"

      export CMAKE_PREFIX_PATH="${prev.spirv-headers}''${CMAKE_PREFIX_PATH:+:$CMAKE_PREFIX_PATH}"
      export NIX_CFLAGS_COMPILE="-isystem ${prev.spirv-headers}/include ''${NIX_CFLAGS_COMPILE:-}"

      # Tauri bundles binaries/<name>-<target> sidecars. build.rs downloads a
      # static ffmpeg unless one is already in place, so put nixpkgs' there.
      cargo build --offline --release -j "$NIX_BUILD_CORES" --target ${rustTarget} \
        -p llama-helper --features vulkan
      mkdir -p frontend/src-tauri/binaries
      cp target/${rustTarget}/release/llama-helper \
        frontend/src-tauri/binaries/llama-helper-${rustTarget}
      cp ${lib.getExe prev.ffmpeg} frontend/src-tauri/binaries/ffmpeg-${rustTarget}
    '';

    preFixup = ''
      gappsWrapperArgs+=(
        # pw-dump: meeting detection; xprop/wmctrl: browser meeting titles.
        --prefix PATH : ${lib.makeBinPath [ prev.pipewire prev.xprop prev.wmctrl prev.ffmpeg ]}
        # The tray (libappindicator-sys) dlopens appindicator at startup and
        # panics without it.
        --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath [ prev.vulkan-loader prev.libayatana-appindicator ]}
        # WebKitGTK's DMA-BUF renderer shows a blank window on some AMD setups.
        --set WEBKIT_DISABLE_DMABUF_RENDERER 1
      )
    '';

    # The fork's suite needs audio devices and models; the Linux additions
    # were tested in the source checkout (cargo test: 416 passed).
    doCheck = false;

    meta = {
      description = "Meetily-ActuallyFree: local meeting transcription with speaker labels";
      homepage = "https://github.com/TylerBuza/Meetily-ActuallyFree";
      license = lib.licenses.mit;
      mainProgram = "meetily";
      platforms = [ "x86_64-linux" ];
    };
  });

  # The package people run: bin/meetily is the launcher (echo-cancelled mic
  # while the app is open, see meetily-actuallyfree/launcher.sh); everything
  # else links to the app, so the .desktop file (Exec=meetily) and icons are
  # the app's own. A launcher change does not rebuild the app.
  meetilyLauncher = prev.writeShellApplication {
    name = "meetily";
    # SC2329: cleanup runs from the EXIT trap only.
    excludeShellChecks = [ "SC2329" ];
    runtimeInputs = [ prev.pipewire prev.wireplumber prev.coreutils prev.gnused ];
    text = ''
      MEETILY_UNWRAPPED=${meetily-actuallyfree-unwrapped}/bin/meetily
    ''
    + builtins.readFile ./meetily-actuallyfree/launcher.sh;
  };
  meetily-actuallyfree = prev.runCommand "meetily-actuallyfree-${meetily-actuallyfree-unwrapped.version}" {
    inherit (meetily-actuallyfree-unwrapped) version meta;
    passthru.unwrapped = meetily-actuallyfree-unwrapped;
  } ''
    mkdir -p $out/bin
    ln -s ${meetily-actuallyfree-unwrapped}/share $out/share
    for f in ${meetily-actuallyfree-unwrapped}/bin/*; do
      [[ $(basename "$f") == meetily ]] || ln -s "$f" $out/bin/
    done
    ln -s ${meetilyLauncher}/bin/meetily $out/bin/meetily
  '';

  # The hook's meeting framing: OBS shows the meeting's window (or the whole
  # screen) before it records; see meetily-actuallyfree/obs-meeting-window.py.
  # The build runs its tests, the window search on Xvfb included.
  meetilyObsWindowPython = prev.python3.withPackages (ps: [ ps.obsws-python ps.xlib ]);
  meetily-obs-window = prev.writeTextFile {
    name = "meetily-obs-window";
    destination = "/bin/meetily-obs-window";
    executable = true;
    text = "#!${meetilyObsWindowPython.interpreter} -I\n"
      + builtins.readFile ./meetily-actuallyfree/obs-meeting-window.py;
    checkPhase = ''
      ${lib.getExe prev.xvfb-run} -a ${meetilyObsWindowPython.interpreter} -I \
        ${./meetily-actuallyfree/obs-meeting-window-test.py} "$target" \
        ${prev.obs-studio.src}/plugins/obs-websocket/docs/generated/protocol.json
    '';
    meta.mainProgram = "meetily-obs-window";
  };

  # Video next to the audio: OBS records while Meetily records. A Meetily
  # lifecycle hook (start|stop), declared in home/meetily.nix; see
  # meetily-actuallyfree/obs-hook.sh. OBS comes from here, not from PATH.
  meetily-obs-hook = prev.writeShellApplication {
    name = "meetily-obs-hook";
    runtimeInputs = [
      meetily-obs-window
      prev.obs-studio
      prev.obs-cmd
      prev.jq
      prev.systemd
      prev.procps
      prev.coreutils
      prev.gnused
    ];
    text = builtins.readFile ./meetily-actuallyfree/obs-hook.sh;
  };
  # `nix run .#meetily-obs-hook-test` — that hook against a real OBS (the
  # user's own recording left alone, a dead Meetily's leftover recording
  # stopped, Custom Output (FFmpeg) refused, ...) on Xvfb in throwaway
  # profiles; see meetily-actuallyfree/obs-hook-test.sh. Run it after
  # changing obs-hook.sh: the smoke test only covers its plain start/stop.
  meetily-obs-hook-test = prev.writeShellApplication {
    name = "meetily-obs-hook-test";
    # SC2329: helpers run indirectly (t NAME COMMAND...) look unused.
    excludeShellChecks = [ "SC2329" ];
    runtimeInputs = [
      prev.obs-cmd
      prev.xvfb-run
      prev.dbus
      prev.xterm
      prev.xprop
      prev.xwininfo
      prev.jq
      prev.procps
      prev.findutils
      prev.diffutils
      prev.coreutils
      prev.gnugrep
      prev.gnused
    ];
    text = ''
      OBS_HOOK=${lib.getExe meetily-obs-hook}
      OBS=${lib.getExe' prev.obs-studio "obs"}
    ''
    + builtins.readFile ./meetily-actuallyfree/obs-hook-test.sh;
  };
  # Meetily's hooks.json running that hook. home/meetily.nix installs this
  # file and the smoke test runs the app on it.
  meetily-obs-hooks-json = prev.writeText "meetily-hooks.json" (builtins.toJSON {
    hooks = {
      recording_started = [ { command = [ (lib.getExe meetily-obs-hook) "start" ]; timeout_secs = 60; } ];
      recording_stopped = [ { command = [ (lib.getExe meetily-obs-hook) "stop" ]; timeout_secs = 30; } ];
    };
  });

  # `nix run .#meetily-actuallyfree-smoke` — end-to-end wiring check
  # (detection → consent notification → recording start → OBS video via the
  # hook → tray stop) in a throwaway profile; see meetily-actuallyfree/smoke.sh.
  smokeNotifyd = prev.python3.withPackages (ps: [ ps.dbus-fast ]);
  meetily-actuallyfree-smoke = prev.writeShellApplication {
    name = "meetily-actuallyfree-smoke";
    # SC2329: helpers run indirectly (check "$@", trap) look unused.
    excludeShellChecks = [ "SC2329" ];
    runtimeInputs = [
      meetily-actuallyfree
      prev.pipewire
      prev.pulseaudio
      prev.dbus
      prev.xvfb-run
      prev.obs-cmd
      prev.jq
      prev.sqlite
      prev.findutils
      prev.xprop
      prev.xwininfo
      prev.procps
      prev.coreutils
      prev.gnugrep
      prev.gnused
    ];
    text = ''
      NOTIFYD=(${lib.getExe smokeNotifyd} ${./meetily-actuallyfree/fake-notifyd.py})
      OBS_HOOK=${lib.getExe meetily-obs-hook}
      HOOKS_JSON=${meetily-obs-hooks-json}
    ''
    + builtins.readFile ./meetily-actuallyfree/smoke.sh;
  };
in
{
  inherit meetily-actuallyfree meetily-actuallyfree-unwrapped meetily-actuallyfree-smoke meetily-obs-hook
    meetily-obs-hook-test meetily-obs-hooks-json;
}
