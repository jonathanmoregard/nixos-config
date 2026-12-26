install -Dm755 @claude_mcp_import_py@ $out/bin/claude-mcp-import
substituteInPlace $out/bin/claude-mcp-import \
  --replace-fail '#!/usr/bin/env python3' '#!@python3@/bin/python3'
PYTHONDONTWRITEBYTECODE=1 CLAUDE_MCP_IMPORT_SRC=$out/bin/claude-mcp-import \
  python3 -W error::ResourceWarning @test_import_py@ -v
