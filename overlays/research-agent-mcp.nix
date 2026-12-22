{ pkgs, venv, src }:
# research-agent-mcp: the wrapper Claude Code spawns as a stdio MCP server;
# ~/.claude.json and the managed MCP policy name it by store path
# (modules/nixos/claude-mcp-servers.nix). The injection-scanner honeypot needs
# ANTHROPIC_API_KEY and OPENAI_API_KEY at startup, or its smoke fails closed
# and the server exits; the in-VM agent needs a Claude Code OAuth token.
#
# The shell wrapper never reads a secret. It execs a Python bootstrap that makes
# itself non-dumpable, loads the agenix files into env (which the server's
# loader prefers over the keyring), runs the server in process, and strips the
# secrets from every subprocess env.
let
  lakera = import ../home/lakera.nix;
  modelArmor = import ../home/model-armor.nix;

  # Raw-value agenix files (no `NAME=` prefix), mapped here so the bootstrap and
  # the wrapper cannot drift apart.
  secretPaths = {
    ANTHROPIC_API_KEY = "/run/agenix/anthropic-api-key";
    OPENAI_API_KEY = "/run/agenix/openai-api-key";
    # injection-scanner L2 (Lakera Guard) fails closed: without a real key the
    # scanner rejects every report.
    LAKERA_API_KEY = "/run/agenix/lakera-api-key";
    # Host-side Exa fast path (depth=fast) only; the in-VM search goes
    # through research-broker, which reads its own copy.
    EXA_API_KEY = "/run/agenix/exa-api-key";
    CLAUDE_CODE_OAUTH_TOKEN = "/run/agenix/claude-token";
    # Tavily, EUIPO, eBay and Tradera keys are root-only and read by
    # research-broker alone (LoadCredential); reading them here would fail.
  };

  researchAgentMcpBootstrap = pkgs.writeText "research-agent-mcp-bootstrap.py" ''
    import ctypes
    import os
    from pathlib import Path
    import runpy
    import subprocess
    import sys

    PR_GET_DUMPABLE = 3
    PR_SET_DUMPABLE = 4

    libc = ctypes.CDLL(None, use_errno=True)
    libc.prctl.argtypes = [
        ctypes.c_int,
        ctypes.c_ulong,
        ctypes.c_ulong,
        ctypes.c_ulong,
        ctypes.c_ulong,
    ]
    libc.prctl.restype = ctypes.c_int


    def prctl(option: int, value: int, label: str) -> int:
        result = libc.prctl(option, value, 0, 0, 0)
        if result == -1:
            error = ctypes.get_errno()
            print(
                f"research-agent-mcp: prctl({label}) failed: "
                f"[Errno {error}] {os.strerror(error)}",
                file=sys.stderr,
            )
            raise SystemExit(1)
        return result


    # Same-UID processes may normally read /proc/<pid>/environ. Disable that
    # access before loading any secret. This must happen in the final Python
    # process because execve resets PR_SET_DUMPABLE to 1 for a normal binary.
    set_result = prctl(PR_SET_DUMPABLE, 0, "PR_SET_DUMPABLE")
    if set_result != 0:
        print(
            "research-agent-mcp: prctl(PR_SET_DUMPABLE) returned "
            f"unexpected result {set_result}",
            file=sys.stderr,
        )
        raise SystemExit(1)

    dumpable = prctl(PR_GET_DUMPABLE, 0, "PR_GET_DUMPABLE")
    if dumpable != 0:
        print(
            "research-agent-mcp: PR_SET_DUMPABLE verification failed: "
            f"PR_GET_DUMPABLE returned {dumpable}, expected 0",
            file=sys.stderr,
        )
        raise SystemExit(1)

    secret_paths = ${builtins.toJSON secretPaths}
    secrets = {}
    for name, path in secret_paths.items():
        try:
            # Command substitution removed every trailing newline in the old
            # shell wrapper. Preserve that behavior, including accepting a
            # deliberately empty placeholder as a configured empty value.
            secrets[name] = os.fsdecode(Path(path).read_bytes()).rstrip("\n")
        except OSError as error:
            print(
                f"research-agent-mcp: cannot read {path}: {error}",
                file=sys.stderr,
            )
            raise SystemExit(1)

    # Do not expose a partially populated environment if any read failed.
    os.environ.update(secrets)
    secrets.clear()

    # execve resets dumpability, so a subprocess that inherited os.environ
    # would recreate the same /proc leak in (for example) the server's git and
    # ssh children. Make Python's subprocess boundary copy the requested
    # environment and remove only these five secret variables. The server
    # already sends agent-side credentials to ssh over stdin, not its env.
    original_popen = subprocess.Popen


    class SecretStrippingPopen(original_popen):
        def __init__(self, *args, **kwargs):
            # `env` is Popen's eleventh positional parameter. Support both
            # spellings so a future caller cannot bypass the boundary merely
            # by passing an otherwise equivalent positional argument.
            env_position = 10
            requested_env = (
                args[env_position]
                if len(args) > env_position
                else kwargs.get("env")
            )
            child_env = dict(os.environ if requested_env is None else requested_env)
            for name in secret_paths:
                child_env.pop(name, None)
                child_env.pop(os.fsencode(name), None)
            if len(args) > env_position:
                positional_args = list(args)
                positional_args[env_position] = child_env
                args = tuple(positional_args)
            else:
                kwargs["env"] = child_env
            super().__init__(*args, **kwargs)


    subprocess.Popen = SecretStrippingPopen

    # Equivalent to `python3 -m mcp_server.server`: argv tail and inherited
    # stdio stay untouched while runpy supplies the module's __main__ context.
    runpy.run_module("mcp_server.server", run_name="__main__", alter_sys=True)
  '';
in
    pkgs.writeShellApplication {
      name = "research-agent-mcp";
      passthru = { inherit venv src; };
      # tesseract: the post-run artifact gate OCRs browser screenshots
      # (mcp_server/artifact_gate.py) before they reach reports/.
      runtimeInputs = [ pkgs.tesseract ];
      text = import ../lib/script.nix ./research-agent-mcp.sh {
        lakeraProjectId = lakera.lakeraProjectId;
        project = modelArmor.project;
        location = modelArmor.location;
        template = modelArmor.template;
        venv = venv;
        researchAgentMcpBootstrap = researchAgentMcpBootstrap;
      };
    }
