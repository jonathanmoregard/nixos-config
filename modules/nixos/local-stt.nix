# local-stt: speech-to-text on this machine's iGPU, for Meetily. A router
# (scripts/local-stt-router.py, local-stt.service) speaks the OpenAI
# transcription API on http://127.0.0.1:8766/v1 and sends each request to one
# of two whisper.cpp servers: whisper-large-v3-turbo detects the language and
# answers everything but Swedish, which KBLab's kb-whisper-large transcribes
# again. turbo repeats phrases and invents sentences on real Swedish speech;
# kb-whisper answers English speech in Swedish.
#
# Whisper encodes a padded 30-second window whatever the clip length, so a
# second turbo server with a 15-second window (-ac 768) takes short clips at
# about half the round trip. One server cannot do both: changing its window
# between requests costs seconds.
#
# The models are not in the Nix store (2 GB, as in offline-ai.nix);
# ConditionPathExists keeps a unit inert until its file is fetched:
#
#   nix shell nixpkgs#python3Packages.huggingface-hub -c sh -c '
#     mkdir -p ~/.local/share/stt-models && cd ~/.local/share/stt-models &&
#     hf download ggerganov/whisper.cpp ggml-large-v3-turbo-q8_0.bin \
#       --revision 5359861c739e955e79d9a303bcbc70fb988958b1 --local-dir whisper.cpp &&
#     hf download KBLab/kb-whisper-large ggml-model-q5_0.bin \
#       --revision d5d5984b4d8f7c4847a8ea203f1976285fb28300 --local-dir kb-whisper-large'
#
# offline-ai.nix stops these units while its model is loaded.
#
# GET|POST /v1/prepare answers 204 and holds the `performance` power profile
# for 30 s while touching ai-throttle's foreground hint; every transcription
# takes the same boost. A dictation client can ping it when recording starts.
{ config, lib, pkgs, ... }:
let
  models = "${config.users.users.jonathan.home}/.local/share/stt-models";
  generalModel = "${models}/whisper.cpp/ggml-large-v3-turbo-q8_0.bin";
  swedishModel = "${models}/kb-whisper-large/ggml-model-q5_0.bin";
  port = 8766; # 8765 is the aggregator MCP backend
  generalPort = 8763;
  swedishPort = 8764;
  generalShortPort = 8762;
  # Encoder frames of the short server's window: 768 of the full 1500 = 15.36 s.
  # The router sends it clips of at most shortSeconds, one second under the
  # window so nothing is chunked; the two numbers stay tied here.
  shortAudioCtx = 768;
  shortSeconds = builtins.floor (shortAudioCtx * 30.0 / 1500) - 1;
  # A short server that accepts but does not answer within this many seconds
  # is given up on and the clip goes to the full-window one (a short clip
  # takes ~1 s; a dictation client waits far less than whisper-server's 600 s).
  shortTimeoutSeconds = 20;

  # Ten shares to every default sibling's one, for the burst a dictation is.
  # IOWeight takes effect only once io is delegated to the user manager. Against
  # a saturating hog the weight buys nothing (the loss is wake-up latency);
  # nix-daemon's SCHED_BATCH (build-coordination.nix) is what helps.
  priority = {
    CPUWeight = 1000;
    IOWeight = 1000;
  };

  # The iGPU does the work; the CPU threads only feed it. -nf (no temperature
  # fallback) on the turbo servers changed no text on real clips and removes the
  # slow outliers. kb-whisper keeps the fallback, whisper's guard against looping
  # on real Swedish speech, which no bench here could judge.
  whisperServer = { model, port, language, audioCtx ? null, noFallback ? false }:
    "${pkgs.whisper-cpp-vulkan}/bin/whisper-server -m ${model} --host 127.0.0.1"
    + " --port ${toString port} -l ${language} -t 4"
    + lib.optionalString noFallback " -nf"
    + lib.optionalString (audioCtx != null) " -ac ${toString audioCtx}";

  backend = { description, model, port, language, audioCtx ? null, noFallback ? false }: {
    inherit description;
    wantedBy = [ "default.target" ];
    unitConfig.ConditionPathExists = model;
    serviceConfig = priority // {
      ExecStart = whisperServer { inherit model port language audioCtx noFallback; };
      Restart = "on-failure";
      RestartSec = 5;
    };
  };
in
{
  systemd.user.services.local-stt-general = backend {
    description = "local-stt: whisper-large-v3-turbo (English, language detection)";
    model = generalModel;
    port = generalPort;
    language = "auto";
    noFallback = true;
  };

  systemd.user.services.local-stt-general-short = backend {
    description = "local-stt: whisper-large-v3-turbo, 15-second window (clips up to ${toString shortSeconds} s)";
    model = generalModel;
    port = generalShortPort;
    language = "auto";
    audioCtx = shortAudioCtx;
    noFallback = true;
  };

  systemd.user.services.local-stt-swedish = backend {
    description = "local-stt: kb-whisper-large (Swedish)";
    model = swedishModel;
    port = swedishPort;
    language = "sv";
  };

  systemd.user.services.local-stt = {
    description = "local-stt: OpenAI-compatible transcription endpoint";
    wantedBy = [ "default.target" ];
    wants = [ "local-stt-general.service" "local-stt-general-short.service" "local-stt-swedish.service" ];
    after = [ "local-stt-general.service" "local-stt-general-short.service" "local-stt-swedish.service" ];
    environment = {
      LOCAL_STT_PORT = toString port;
      LOCAL_STT_GENERAL = "http://127.0.0.1:${toString generalPort}";
      LOCAL_STT_GENERAL_SHORT = "http://127.0.0.1:${toString generalShortPort}";
      LOCAL_STT_SHORT_SECONDS = toString shortSeconds;
      LOCAL_STT_SHORT_TIMEOUT = toString shortTimeoutSeconds;
      LOCAL_STT_SWEDISH = "http://127.0.0.1:${toString swedishPort}";
      # Only Swedish and English are spoken here. Detection over all languages
      # misreads short Swedish clips as other languages, often Nordic ones, so a
      # Nordic guess counts as Swedish.
      LOCAL_STT_LANGUAGES = "sv:no:nn:da:is:fo,en";
      # The record-start boost: power-profiles-daemon's client (the daemon itself is
      # the desktop's) and the hint file, named once in ai-throttle.nix.
      LOCAL_STT_POWERPROFILESCTL = "${pkgs.power-profiles-daemon}/bin/powerprofilesctl";
      LOCAL_STT_NICE = "${pkgs.coreutils}/bin/nice";
      LOCAL_STT_THROTTLE_HINT = config.services.aiThrottle.foregroundHint;
    };
    serviceConfig = priority // {
      ExecStart = "${pkgs.python3}/bin/python3 ${../../scripts/local-stt-router.py}";
      Restart = "on-failure";
      RestartSec = 5;
    };
  };
}
