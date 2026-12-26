echo @import@
python3 @importer_contract_py@ @claude_mcp_import_py@ \
  @claude_code_mcp_servers_json@ \
  @claude_code_managed_settings_d_50_mcp_json@ \
  @names@
touch $out
