# egress-sink: the local debounce proxy every client points at instead of a
# third-party API (http://127.0.0.1:9464/s/<slug>/<path>). It paces each host,
# spends a per-host budget, and after upstream pushback refuses with 429 and
# Retry-After until the cooldown ends. Source: claude-config runtime/egress-sink.
# Sinks are registered in ~/.claude/egress-sinks.json (claude-config, via PR).
{ pkgs, ... }:
{
  home.packages = [ pkgs.egress-sink ];

  systemd.user.services.egress-sink = {
    Unit = {
      Description = "Local egress debounce proxy (egress-sink)";
      After = [ "network.target" ];
      # A proxy that is down invites calling the upstream directly; never give up.
      StartLimitIntervalSec = 0;
    };

    Service = {
      Type = "simple";
      ExecStart = "${pkgs.egress-sink}/bin/egress-sink serve";
      Restart = "always";
      RestartSec = "2s";
      # Cooldowns persist in ~/.local/state/egress-sink/cooldowns.json.
      StateDirectory = "egress-sink";

      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = "read-only";
      ReadWritePaths = "%h/.local/state/egress-sink";
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
    };

    Install.WantedBy = [ "default.target" ];
  };
}
