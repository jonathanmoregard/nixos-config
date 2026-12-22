# aggregator: the personal search index behind `aggregator_search_memory`,
# packaged so aggregator-ingest.service runs a pinned build, never the working
# tree in ~/Repos/aggregator.
#
# uv2nix, not buildPythonApplication: the set comes from the repo's uv.lock, so
# a dependency added upstream arrives with the source bump instead of failing
# at runtime. Once the aggregator's own flake has a working package, delete
# this file and consume `aggregator.packages.${system}.default`. python311
# matches the repo's .python-version; the lock resolves differently for 3.14.
#
# en_core_web_lg: without it, scrub.py silently drops to regex-only PII
# detection while still stamping rows as Presidio-scrubbed. It is not on PyPI,
# so it is fetched as a release wheel and put on PYTHONPATH, where spaCy finds
# its entry points; that avoids depending on pyproject-nix's package-set
# internals.
#
# Bumping: edit the rev in flake.nix's `aggregator-src.url`, then
# `nix flake lock`; `nix flake update aggregator-src` changes nothing for a
# pinned rev. The locked rev is also the schema version ingest stamps on
# cache.db (see `aggregator-src` in flake.nix).
{ pyproject-nix, uv2nix, pyproject-build-systems, src }:
final: prev:
let
  inherit (prev) lib;
  python = prev.python311;

  workspace = uv2nix.lib.workspace.loadWorkspace { workspaceRoot = src; };

  pythonSet =
    (prev.callPackage pyproject-nix.build.packages { inherit python; })
      .overrideScope (lib.composeManyExtensions [
        pyproject-build-systems.overlays.default
        (workspace.mkPyprojectOverlay { sourcePreference = "wheel"; })
      ]);

  venv = pythonSet.mkVirtualEnv "aggregator-env" workspace.deps.default;

  # Must stay inside spacy's own `>=3.8.0,<3.9.0` range; bump both together or
  # Presidio silently falls back.
  spacyModel = prev.stdenvNoCC.mkDerivation rec {
    pname = "en_core_web_lg";
    version = "3.8.0";

    src = prev.fetchurl {
      url = "https://github.com/explosion/spacy-models/releases/download/${pname}-${version}/${pname}-${version}-py3-none-any.whl";
      hash = "sha256-KT6VR6ZVslSZGYqxWlJbBblAenXxAlXkBejDhUMpq2M="; # pragma: allowlist secret
    };

    nativeBuildInputs = [ prev.unzip ];
    dontConfigure = true;
    dontBuild = true;

    unpackPhase = ''
      runHook preUnpack
      mkdir -p wheel
      unzip -q "$src" -d wheel
      runHook postUnpack
    '';

    installPhase = ''
      runHook preInstall
      mkdir -p "$out/${python.sitePackages}"
      cp -r wheel/. "$out/${python.sitePackages}/"
      # Fail the BUILD, not the next ingest run, if the wheel layout ever
      # changes. entry_points.txt is the file catalogue reads to register
      # the model, so its absence is exactly the shape that would put
      # production back on the regex path without anything going red.
      test -d "$out/${python.sitePackages}/${pname}"
      test -f "$out/${python.sitePackages}/${pname}-${version}.dist-info/entry_points.txt"
      runHook postInstall
    '';

    meta = with lib; {
      description = "spaCy large English pipeline, required by presidio-analyzer";
      homepage = "https://github.com/explosion/spacy-models";
      license = licenses.mit;
      platforms = platforms.all;
    };
  };
in
{
  aggregator = prev.runCommand "aggregator-0.0.1"
    {
      nativeBuildInputs = [ prev.makeWrapper ];
      passthru = { inherit venv spacyModel python; };
      meta = with lib; {
        description = "Personal aggregator: local full-text index over the user's own history";
        mainProgram = "aggregator";
        platforms = platforms.linux;
      };
    } (import ../lib/script.nix ./aggregator-0-0-1.sh {
      venv = venv;
      spacyModel = spacyModel;
      sitePackages = python.sitePackages;
      secret_redact = final.secret-redact;
    });
}
