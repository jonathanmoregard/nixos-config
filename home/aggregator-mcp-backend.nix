# One model-owning aggregator MCP server for every local Claude/Codex pane.
{ pkgs, ... }:
let
  prepareToken = pkgs.writeShellApplication {
    name = "aggregator-mcp-prepare-token";
    runtimeInputs = [ pkgs.coreutils ];
    text = builtins.readFile ./aggregator-mcp-prepare-token.sh;
  };
in
{
  # The `aggregator` CLI and the stdio `aggregator-mcp` proxy every pane
  # launches (~/.claude.json names /etc/profiles/per-user/jonathan/bin/aggregator-mcp).
  # The same `pkgs.aggregator` the ingest timer and this backend exec.
  home.packages = [ pkgs.aggregator ];

  systemd.user.tmpfiles.rules = [
    "d %h/.local/share/aggregator 0700 - - -"
  ];

  systemd.user.services.aggregator-mcp-backend = {
    Unit = {
      Description = "Shared aggregator MCP backend";
      Documentation = [ "https://github.com/jonathanmoregard/aggregator" ];
      After = [ "network.target" ];
    };

    Service = {
      Type = "simple";
      RuntimeDirectory = "aggregator-mcp";
      RuntimeDirectoryMode = "0700";
      RuntimeDirectoryPreserve = "restart";
      ExecStartPre = "${prepareToken}/bin/aggregator-mcp-prepare-token";
      ExecStart = "${pkgs.aggregator}/bin/aggregator-mcp-backend";
      Restart = "on-failure";
      RestartSec = "5s";

      # Restartable and owns no ingest claim, so a hard kill cannot poison a
      # row. It loads no model: its footprint is the process plus mapped
      # cache.db pages, which count against the cgroup. Peak is about 230 MiB;
      # the limits stop only a runaway.
      MemoryAccounting = true;
      MemoryHigh = "1G";
      MemoryMax = "2G";

      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = "read-only";
      ReadWritePaths = "%h/.local/share/aggregator";
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" ];
      IPAddressDeny = "any";
      IPAddressAllow = "localhost";
    };

    Install.WantedBy = [ "default.target" ];
  };
}
