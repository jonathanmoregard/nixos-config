# The module's own checks (eval.nix), then the real importer fed the primary
# host's generated list: the module and the importer must agree on its shape.
{ pkgs, hostConfig, claude-config-src }:
let
  etc = hostConfig.environment.etc;
  # claude-config's runtime/mcp-servers.json registers the same servers for
  # Codex and e2e arms; a client timeout that differs there tests and syncs a
  # value Claude Code never applies.
  claudeConfigServers = pkgs.lib.importJSON "${claude-config-src}/runtime/mcp-servers.json";
  timeoutDrift = pkgs.lib.concatLists (pkgs.lib.mapAttrsToList
    (name: s:
      let theirs = claudeConfigServers.${name}.timeout or null; in
      pkgs.lib.optional (claudeConfigServers ? ${name} && s.timeout != theirs)
        "${name}: ${builtins.toJSON s.timeout} here, ${builtins.toJSON theirs} in claude-config")
    hostConfig.claude.mcp.servers);
  names = pkgs.writeText "claude-mcp-names.json"
    (builtins.toJSON (builtins.attrNames hostConfig.claude.mcp.servers));
in
assert timeoutDrift == [ ] || throw "MCP client timeouts disagree with claude-config: ${pkgs.lib.concatStringsSep "; " timeoutDrift}";
pkgs.runCommand "claude-mcp-policy" { nativeBuildInputs = [ pkgs.python3 ]; } (import ../../lib/script.nix ./claude-mcp-policy.sh {
  import = pkgs.lib.escapeShellArg (import ./eval.nix { inherit (pkgs) lib; });
  importer_contract_py = ./importer_contract.py;
  claude_mcp_import_py = ../../scripts/claude-mcp-import.py;
  claude_code_mcp_servers_json = etc."claude-code/mcp-servers.json".source;
  claude_code_managed_settings_d_50_mcp_json = etc."claude-code/managed-settings.d/50-mcp.json".source;
  names = names;
})
