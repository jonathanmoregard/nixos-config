# MCP servers built from pinned source inputs instead of run from a writable
# checkout. Python ones with uv2nix from each repo's own uv.lock (rationale,
# wheels, bump procedure: overlays/aggregator.nix; interpreters follow each
# repo's .python-version, which is what uv ran). The TypeScript ones from
# claude-config's runtime/mcps npm lock, below.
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

  # The TypeScript servers on the official MCP SDK: one npm package
  # (runtime/mcps: package.json, package-lock.json, lib/ beside one directory
  # per server), installed once. Node refuses to strip types under
  # node_modules, so the tree lives in share/, laid out as runtime/ is: the
  # servers open ../../scripts and ../../hooks relative to their server.mts.
  mcpsSrc = "${claude-config-src}/runtime/mcps";
  mcpsPackage = lib.importJSON "${mcpsSrc}/package.json";
  mcpsLock = lib.importJSON "${mcpsSrc}/package-lock.json";
  nodejs = prev.nodejs_22;
  claude-mcps = prev.stdenv.mkDerivation {
    pname = mcpsPackage.name;
    inherit (mcpsPackage) version;
    src = mcpsSrc;
    # Dev dependencies (the compiler and its per-platform binaries) are
    # never run here, so they are neither fetched nor installed.
    npmDeps = prev.importNpmLock {
      npmRoot = mcpsSrc;
      package = removeAttrs mcpsPackage [ "devDependencies" ];
      packageLock = mcpsLock // {
        packages = lib.filterAttrs (_: p: !(p.dev or false))
          (mcpsLock.packages // { "" = removeAttrs mcpsLock.packages."" [ "devDependencies" ]; });
      };
    };
    nativeBuildInputs = [ nodejs prev.importNpmLock.npmConfigHook ];
    dontBuild = true;
    installPhase = ''
      runHook preInstall
      root=$out/share/claude-config
      mkdir -p $root/mcps
      cp -r ./. $root/mcps/
      install -Dm555 ${claude-config-src}/runtime/scripts/record-user-unit-failure \
        $root/scripts/record-user-unit-failure
      install -Dm444 ${claude-config-src}/runtime/scripts/agent-e2e/agent_e2e.py \
        $root/scripts/agent-e2e/agent_e2e.py
      install -Dm444 ${claude-config-src}/runtime/hooks/secret_redaction.py \
        $root/hooks/secret_redaction.py
      runHook postInstall
    '';
  };

  # One wrapper per server, so a profile gets bin/<name> and not the tree.
  mkTsMcp = name: dir: flags:
    prev.runCommand name
      {
        nativeBuildInputs = [ prev.makeWrapper ];
        passthru.tree = claude-mcps;
        meta.mainProgram = name;
      } ''
      makeWrapper ${nodejs}/bin/node $out/bin/${name} \
        --add-flags "${claude-mcps}/share/claude-config/mcps/${dir}/server.mts ${flags}"
    '';
in
{
  inherit claude-mcps;
  xed-draft-mcp = mkTsMcp "xed-draft-mcp" "xed-draft" "";
  flash-broker-mcp = mkTsMcp "flash-broker-mcp" "flash-broker" "";
  smarthome-ssh-mcp = mkTsMcp "smarthome-ssh-mcp" "smarthome-ssh" "";
  git-broker-mcp = mkTsMcp "git-broker-mcp" "git-broker" "";
  jobs-broker-mcp = mkTsMcp "jobs-broker-mcp" "jobs-broker" "";
  agent-e2e-broker-mcp = mkTsMcp "agent-e2e-broker-mcp" "agent-e2e-broker" "";
  github-mux-mcp = mkTsMcp "github-mux-mcp" "github-mux" "";
  # config.json ships in the tree and names the child binary and the excluded
  # tools; server.mts requires --config.
  github-mux = mkTsMcp "github-mux" "github-mux"
    "--config ${claude-mcps}/share/claude-config/mcps/github-mux/config.json";

  research-agent-mcp = final.callPackage ./research-agent-mcp.nix {
    venv = researchAgentVenv;
    # The microvm shares drop this path's context. Under lazy trees
    # (Determinate Nix) a flake input's path without context is an unrealised
    # placeholder; a derivation's output path is real under any evaluator.
    src = prev.runCommand "research-agent-src" { } "cp -r ${research-agent-src} $out";
  };
}
