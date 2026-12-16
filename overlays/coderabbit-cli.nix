# coderabbit-cli: CodeRabbit's official review CLI (`coderabbit`, `cr`).
#
# claude-config's close-out review runs `coderabbit review --agent` as an
# extra pass on security-tier changes; it replaced the retired
# coderabbit-broker (#465). Auth is the user's own `coderabbit auth login`,
# kept in the desktop keyring through libsecret, so no agenix secret.
#
# Upstream ships a prebuilt Bun-compiled binary and no source; this is the
# zip its install script downloads. Pin version + SRI hash; bump on release
# (https://cli.coderabbit.ai/releases/latest/VERSION).
final: prev:
let
  version = "0.9.9";
in
{
  coderabbit-cli = prev.stdenv.mkDerivation {
    pname = "coderabbit-cli";
    inherit version;

    src = prev.fetchurl {
      url = "https://cli.coderabbit.ai/releases/${version}/coderabbit-linux-x64.zip";
      hash = "sha256-w613sEVx50rnZkm72GH7X3SgFn9Wc2Xzn/E/ffCcDi0="; # pragma: allowlist secret
    };

    nativeBuildInputs = [ prev.unzip prev.autoPatchelfHook ];
    buildInputs = [ prev.libsecret ];

    unpackPhase = "unzip $src";
    # Stripping corrupts the Bun runtime's embedded payload.
    dontStrip = true;

    installPhase = ''
      runHook preInstall
      install -Dm755 coderabbit $out/bin/coderabbit
      ln -s $out/bin/coderabbit $out/bin/cr
      runHook postInstall
    '';

    meta = with prev.lib; {
      description = "CodeRabbit AI code review CLI";
      homepage = "https://docs.coderabbit.ai/cli";
      license = licenses.unfree;
      sourceProvenance = [ sourceTypes.binaryNativeCode ];
      platforms = [ "x86_64-linux" ];
      mainProgram = "coderabbit";
    };
  };
}
