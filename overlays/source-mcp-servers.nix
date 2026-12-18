# MCP servers that used to run from a writable checkout through `uv run`,
# built from pinned source inputs with uv2nix from each repo's own uv.lock.
# Rationale (uv2nix, wheels, bump procedure): overlays/aggregator.nix.
# Interpreters follow each repo's .python-version, which is what uv ran.
{ pyproject-nix, uv2nix, pyproject-build-systems, research-agent-src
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
  # TypeScript servers on the official MCP SDK, each built from its own
  # package-lock.json by the template the building-mcp-servers skill ships.
  mkTsMcp = dir:
    let src = "${claude-config-src}/runtime/mcps/${dir}"; in
    import "${claude-config-src}/runtime/skills/building-mcp-servers/template/package.nix" {
      pkgs = prev;
      inherit src;
      pname = "${dir}-mcp";
      inherit (lib.importJSON "${src}/package.json") version;
    };
in
{
  xed-draft-mcp = mkTsMcp "xed-draft";
  flash-broker-mcp = mkTsMcp "flash-broker";
  smarthome-ssh-mcp = mkTsMcp "smarthome-ssh";

  research-agent-mcp = final.callPackage ./research-agent-mcp.nix {
    venv = researchAgentVenv;
    # The microvm shares drop this path's context. Under lazy trees
    # (Determinate Nix) a flake input's path without context is an unrealised
    # placeholder; a derivation's output path is real under any evaluator.
    src = prev.runCommand "research-agent-src" { } "cp -r ${research-agent-src} $out";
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
