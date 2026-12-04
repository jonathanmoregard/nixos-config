# MCP servers that used to run from a writable checkout through `uv run`,
# built from pinned source inputs with uv2nix from each repo's own uv.lock.
# Rationale (uv2nix, wheels, bump procedure): overlays/aggregator.nix.
# Interpreters follow each repo's .python-version, which is what uv ran.
{ pyproject-nix, uv2nix, pyproject-build-systems, research-agent-src, gdocs-review-mcp-src
, claude-config-src }:
final: prev:
let
  inherit (prev) lib;

  mkVenv = { name, src, python, overrides ? (_: _: { }) }:
    let
      workspace = uv2nix.lib.workspace.loadWorkspace { workspaceRoot = src; };
      pythonSet =
        (prev.callPackage pyproject-nix.build.packages { inherit python; })
          .overrideScope (lib.composeManyExtensions [
            pyproject-build-systems.overlays.default
            (workspace.mkPyprojectOverlay { sourcePreference = "wheel"; })
            overrides
          ]);
    in
    pythonSet.mkVirtualEnv name workspace.deps.default;

  # The broker's terminal-stop timing, in seconds, from its operator inputs
  # (research-agent broker/config.py); null when src ships no broker. Read
  # from the input like hasBroker (no import-from-derivation); a constant
  # renamed upstream fails evaluation here instead of drifting.
  # research-broker.nix asserts its TimeoutStopSec covers it.
  brokerStop =
    let
      file = "${research-agent-src}/broker/config.py";
      text = builtins.readFile file;
      num = name:
        let m = builtins.match ".*\n${name} = ([0-9.]+)\n.*" text;
        in if m == null then throw "${file}: no `${name} = <seconds>` line" else builtins.fromJSON (builtins.head m);
      scraperBlock = builtins.match ".*\nSCRAPER_TIMEOUT_S = \\{([^}]*)}.*" text;
      scraperRoutes =
        if scraperBlock == null then throw "${file}: no SCRAPER_TIMEOUT_S table"
        else map (m: builtins.fromJSON (builtins.head m))
          (builtins.filter builtins.isList (builtins.split ": ([0-9.]+)" (builtins.head scraperBlock)));
    in
    if !builtins.pathExists file then null else {
      runsBudget = num "DRAIN_RUNS_BUDGET_S";
      readGrace = num "DRAIN_READ_GRACE_S";
      # A capability read that can precede an open, act or intercept.
      healthRead = num "SCRAPER_HEALTH_TIMEOUT_S";
      longestRoute = lib.foldl' lib.max (num "KEYED_ROUTE_DEADLINE_S") scraperRoutes;
    };

  researchAgentVenv = mkVenv {
    name = "research-agent-env";
    src = research-agent-src;
    python = prev.python312;
    # uv.lock records no build backend for a git source; this is the one
    # injection-scanner's own pyproject declares.
    overrides = pyFinal: pyPrev: {
      injection-scanner = pyPrev.injection-scanner.overrideAttrs (old: {
        nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ pyFinal.resolveBuildSystem { setuptools = [ ]; };
      });
    };
  };

  gdocsVenv = mkVenv {
    name = "gdocs-review-mcp-env";
    src = gdocs-review-mcp-src;
    python = prev.python311;
  };

  githubMuxDir = "${claude-config-src}/runtime/mcps/github-mux";
  # uv2nix only names a script it gets as a path value; a flake input is a
  # store-path string, readable in pure eval because it is a locked input.
  githubMuxScript = uv2nix.lib.scripts.loadScript {
    script = /. + builtins.unsafeDiscardStringContext "${githubMuxDir}/server.py";
  };
  githubMuxVenv = githubMuxScript.mkVirtualEnv {
    pythonSet =
      (prev.callPackage pyproject-nix.build.packages { python = prev.python313; })
        .overrideScope (lib.composeManyExtensions [
          pyproject-build-systems.overlays.default
          (githubMuxScript.mkOverlay { sourcePreference = "wheel"; })
        ]);
  };
in
{
  research-agent-mcp = final.callPackage ./research-agent-mcp.nix {
    venv = researchAgentVenv;
    # The microvm shares drop this path's context. Under lazy trees
    # (Determinate Nix) a flake input's path without context is an unrealised
    # placeholder; a derivation's output path is real under any evaluator.
    src = prev.runCommand "research-agent-src" { } "cp -r ${research-agent-src} $out";
    # Read from the input, not from `src`: a path inside a derivation output
    # would make evaluation build it first (import-from-derivation).
    hasBroker = builtins.pathExists "${research-agent-src}/broker/server.py";
    inherit brokerStop;
  };

  # Tools are fixed here so the registered argv is the bare store path.
  # load_dotenv(override=False) keeps uv --env-file's precedence: a variable
  # already in the environment wins over the file.
  gdocs-review-mcp = prev.writeTextFile {
    name = "gdocs-review-mcp";
    destination = "/bin/gdocs-review-mcp";
    executable = true;
    text = ''
      #!${gdocsVenv}/bin/python3
      import os
      import sys

      from dotenv import load_dotenv

      env_file = os.path.expanduser("~/.config/gdocs-review-mcp/env")
      if not os.path.isfile(env_file):
          print(f"gdocs-review-mcp: no environment file at {env_file}", file=sys.stderr)
          raise SystemExit(2)
      load_dotenv(env_file, override=False)

      server = "${gdocsVenv}/bin/workspace-mcp"
      os.execv(
          server,
          [server, "--transport", "stdio", "--single-user", "--tools", "docs", "docs_preview", *sys.argv[1:]],
      )
    '';
    derivationArgs.passthru.venv = gdocsVenv;
    meta.mainProgram = "gdocs-review-mcp";
  };

  # config.json comes from the same rev: it names the child binary and the
  # excluded tools, and its schema is server.py's.
  github-mux =
    prev.runCommand "github-mux"
      {
        nativeBuildInputs = [ prev.makeWrapper ];
        passthru.venv = githubMuxVenv;
      } ''
      makeWrapper ${githubMuxVenv}/bin/python $out/bin/github-mux \
        --add-flags "${githubMuxDir}/server.py --config ${githubMuxDir}/config.json"
    '';
}
