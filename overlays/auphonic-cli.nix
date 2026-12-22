# auphonic-cli: the official Auphonic client, used by tts-tool's `--enhance` to
# remove breaths and mouth noise from voice samples before Fish Audio's
# voices.create.
#
# fetchurl, not buildGoModule: upstream ships only a prebuilt static binary.
# linux/amd64 only, the one artifact pinned here.
final: prev:
let
  pname = "auphonic-cli";
  version = "1.1.3";
in
{
  auphonic-cli = prev.stdenvNoCC.mkDerivation {
    inherit pname version;

    src = prev.fetchurl {
      url = "https://auphonic.com/media/cli/auphonic-cli_${version}_linux_amd64.tar.gz";
      hash = "sha256-wxS4zTgBtfrFfGjFybi2ee98f3RF9pSKTcFOTA8WhsE="; # pragma: allowlist secret
    };

    sourceRoot = ".";

    dontConfigure = true;
    dontBuild = true;

    installPhase = ''
      runHook preInstall
      install -Dm755 auphonic $out/bin/auphonic
      runHook postInstall
    '';

    meta = with prev.lib; {
      description = "Auphonic CLI for audio post-processing (denoise, debreath, leveling)";
      homepage = "https://auphonic.com/cli";
      license = licenses.unfree;
      platforms = [ "x86_64-linux" ];
      mainProgram = "auphonic";
    };
  };
}
