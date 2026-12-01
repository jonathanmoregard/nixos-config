mkdir -p "$out/mcp_server"
touch "$out/mcp_server/__init__.py"
cp @researchAgentMcpProbePy@ "$out/mcp_server/server.py"
cp @researchAgentMcpProbePyproject@ "$out/pyproject.toml"
