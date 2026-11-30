# The module's own checks (eval.nix), then the real importer fed the primary
# host's generated list: the module and the importer must agree on its shape.
{ pkgs, hostConfig }:
let
  etc = hostConfig.environment.etc;
  names = pkgs.writeText "claude-mcp-names.json"
    (builtins.toJSON (builtins.attrNames hostConfig.claude.mcp.servers));
in
pkgs.runCommand "claude-mcp-policy" { nativeBuildInputs = [ pkgs.python3 ]; } (import ../../lib/script.nix ./claude-mcp-policy.sh {
  import = pkgs.lib.escapeShellArg (import ./eval.nix { inherit (pkgs) lib; });
  importer_contract_py = ./importer_contract.py;
  claude_mcp_import_py = ../../scripts/claude-mcp-import.py;
  claude_code_mcp_servers_json = etc."claude-code/mcp-servers.json".source;
  claude_code_managed_settings_d_50_mcp_json = etc."claude-code/managed-settings.d/50-mcp.json".source;
  names = names;
})
