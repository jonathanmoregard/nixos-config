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
  git-broker-mcp = mkTsMcp "git-broker";
  # Not an MCP server, but packaged the same way: the debounce proxy.
  egress-sink =
    let src = "${claude-config-src}/runtime/egress-sink"; in
    import "${claude-config-src}/runtime/skills/building-mcp-servers/template/package.nix" {
      pkgs = prev;
      inherit src;
      pname = "egress-sink";
      inherit (lib.importJSON "${src}/package.json") version;
    };
  # ExecStopPost runs the failure recorder from ../../scripts relative to
  # server.mts, so the package ships it at that path.
  jobs-broker-mcp = (mkTsMcp "jobs-broker").overrideAttrs (old: {
    postInstall = (old.postInstall or "") + ''
      install -Dm555 ${claude-config-src}/runtime/scripts/record-user-unit-failure \
        $out/scripts/record-user-unit-failure
    '';
  });
  # The broker runs its post-campaign scrub from ../../scripts/agent-e2e
  # relative to server.mts, and the scrub loads its redaction client from
  # ../../hooks relative to itself, so the package ships both at those paths.
  agent-e2e-broker-mcp = (mkTsMcp "agent-e2e-broker").overrideAttrs (old: {
    postInstall = (old.postInstall or "") + ''
      install -Dm444 ${claude-config-src}/runtime/scripts/agent-e2e/agent_e2e.py \
        $out/scripts/agent-e2e/agent_e2e.py
      install -Dm444 ${claude-config-src}/runtime/hooks/secret_redaction.py \
        $out/hooks/secret_redaction.py
    '';
  });

  # The artl_verdict MCP server plus the hooks that witness it and post
  # commit statuses (claude-config runtime/mcps/commit-status). Each hook is a
  # top-level entry <name>.mts of the same package, installed as
  # claude-<name> beside the server's bin; settings.json runs them from
  # /run/current-system/sw/bin. The bins come from the entry files, not from a
  # list kept here: claude-config's commit-status-settings test pins every
  # settings.json reference to an entry file, both ways. server.mts reads the
  # verdict schema at ../../skills/... relative to itself, so the package ships
  # it at that path.
  commit-status-mcp = (mkTsMcp "commit-status").overrideAttrs (old: {
    postInstall = (old.postInstall or "") + ''
      install -Dm444 ${claude-config-src}/runtime/skills/advice-refine-test-loop/verdict-schema.json \
        $out/skills/advice-refine-test-loop/verdict-schema.json
      for file in $out/share/commit-status-mcp/*.mts; do
        entry=$(basename "$file" .mts)
        [ "$entry" = server ] && continue
        makeWrapper ${prev.nodejs_22}/bin/node $out/bin/claude-$entry \
          --add-flags "$file"
      done
      # The server runs every git inside bubblewrap and refuses without it,
      # so both come from the package, not from the session's PATH.
      wrapProgram $out/bin/commit-status-mcp \
        --prefix PATH : ${lib.makeBinPath [ prev.bubblewrap prev.git ]}
    '';
  });

  research-agent-mcp = final.callPackage ./research-agent-mcp.nix {
    venv = researchAgentVenv;
    # The microvm shares drop this path's context. Under lazy trees
    # (Determinate Nix) a flake input's path without context is an unrealised
    # placeholder; a derivation's output path is real under any evaluator.
    src = prev.runCommand "research-agent-src" { } "cp -r ${research-agent-src} $out";
  };

  # config.json ships inside the package and names the child binary and
  # the excluded tools; server.mts requires --config.
  github-mux =
    let mux = mkTsMcp "github-mux"; in
    prev.runCommand "github-mux"
      {
        nativeBuildInputs = [ prev.makeWrapper ];
        passthru.mcp = mux;
      } ''
      makeWrapper ${mux}/bin/github-mux-mcp $out/bin/github-mux \
        --add-flags "--config ${mux}/share/github-mux-mcp/config.json"
    '';
}
