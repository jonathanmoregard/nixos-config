"""vm-egress-switchover: the load generator, run inside the real MCP wrapper.

On PYTHONPATH only for lane-mcp's spawns (with LANE_LOADGEN set), so Python
imports this at startup of the wrapper's final process, before the
bootstrap runs. Everything the bootstrap does still happens (dumpability
off, the /run/agenix reads into os.environ, the secret-stripping Popen);
only its last line, runpy.run_module("mcp_server.server", run_name="__main__"),
is handed to lane_loadgen.main(), which imports that same packaged module
and drives _run_agent itself (see loadgen.py for what that leaves out).
"""
import os

if os.environ.get("LANE_LOADGEN"):
    import runpy

    _run_module = runpy.run_module

    def _lane_run_module(mod_name, init_globals=None, run_name=None, alter_sys=False):
        if mod_name != "mcp_server.server" or run_name != "__main__":
            return _run_module(mod_name, init_globals, run_name, alter_sys)
        import lane_loadgen

        lane_loadgen.main()
        return {}

    runpy.run_module = _lane_run_module
