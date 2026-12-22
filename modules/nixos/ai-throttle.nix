# host-telemetry writes one JSON line a minute to ~/.local/state/host-telemetry/,
# to check "the fans were loud" against.
{ config, lib, pkgs, ... }:
{
  options.services.aiThrottle.foregroundHint = lib.mkOption {
    type = lib.types.str;
    default = "%t/ai-throttle/foreground-hint";
    description = ''
      File the local-stt router touches when a recording starts and when a
      transcription begins. systemd specifiers apply (%t is the runtime dir).
    '';
  };

  config.systemd.user.services.host-telemetry = {
    description = "Log temperatures, power and per-unit CPU/iGPU use once a minute";
    wantedBy = [ "default.target" ];
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 ${../../scripts/host-telemetry.py}";
      Restart = "always";
      RestartSec = 30;
      Nice = 10;
    };
  };
}
