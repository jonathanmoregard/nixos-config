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
in
{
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

  # The artl_verdict MCP server plus the hooks that witness it and post
  # commit statuses (claude-config runtime/mcps/commit-status), built from its
  # own package-lock.json. Node refuses to strip types from a .mts under
  # node_modules, so the package directory, its node_modules included, lives
  # in share/. Each hook is a top-level entry <name>.mts, installed as
  # claude-<name>; settings.json runs them from /run/current-system/sw/bin.
  # The bins come from the entry files, not from a list kept here:
  # claude-config's commit-status-settings test pins every settings.json
  # reference to an entry file, both ways. server.mts reads the verdict schema
  # at ../../skills/... relative to itself, so the package ships it there. The
  # server runs every git inside bubblewrap and refuses without it, so both
  # come from the package, not from the session's PATH.
  commit-status-mcp =
    let src = "${claude-config-src}/runtime/mcps/commit-status"; in
    prev.buildNpmPackage {
      pname = "commit-status-mcp";
      inherit (lib.importJSON "${src}/package.json") version;
      inherit src;
      npmDeps = prev.importNpmLock { npmRoot = src; };
      npmConfigHook = prev.importNpmLock.npmConfigHook;
      nodejs = prev.nodejs_22;
      dontNpmBuild = true;
      nativeBuildInputs = [ prev.makeWrapper ];
      installPhase = ''
        runHook preInstall
        mkdir -p $out/share/commit-status-mcp $out/bin
        cp -r ./. $out/share/commit-status-mcp/
        install -Dm444 ${claude-config-src}/runtime/skills/advice-refine-test-loop/verdict-schema.json \
          $out/skills/advice-refine-test-loop/verdict-schema.json
        for file in $out/share/commit-status-mcp/*.mts; do
          entry=$(basename "$file" .mts)
          [ "$entry" = server ] && continue
          makeWrapper ${prev.nodejs_22}/bin/node $out/bin/claude-$entry \
            --add-flags "$file"
        done
        makeWrapper ${prev.nodejs_22}/bin/node $out/bin/commit-status-mcp \
          --add-flags $out/share/commit-status-mcp/server.mts \
          --prefix PATH : ${lib.makeBinPath [ prev.bubblewrap prev.git ]}
        runHook postInstall
      '';
    };
}
