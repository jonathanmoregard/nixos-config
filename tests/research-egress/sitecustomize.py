"""vm-research-egress: one research call, run inside the real MCP wrapper.

On PYTHONPATH only for the lane's spawns (with LANE_CALL set), so Python
imports this at startup of the wrapper's final process, before the bootstrap
runs. Everything the bootstrap does still happens (dumpability off, the
/run/agenix reads into os.environ, the secret-stripping Popen); only its last
line, runpy.run_module("mcp_server.server", run_name="__main__"), is handed to
lane_call.main(), which imports that same packaged module and makes one call.
"""
import os

if os.environ.get("LANE_CALL"):
    import runpy

    _run_module = runpy.run_module

    def _lane_run_module(mod_name, init_globals=None, run_name=None, alter_sys=False):
        if mod_name != "mcp_server.server" or run_name != "__main__":
            return _run_module(mod_name, init_globals, run_name, alter_sys)
        import lane_call

        lane_call.main()
        return {}

    runpy.run_module = _lane_run_module
