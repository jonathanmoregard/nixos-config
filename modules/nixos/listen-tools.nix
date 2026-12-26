# listen-tools: CLI pipeline that turns Substack articles into MP3s.
#
#   substack-url-tool --format markdown $URL \
#     | prose-decorate \
#     | tts-tool -o out.mp3
#
# The binaries come from their own flakes through the overlay in flake.nix. The
# wrappers here pass API keys as `<KEY>_FILE` paths (Fish, Anthropic), so the
# key itself never enters argv or env; Auphonic's CLI has no `_FILE` form, so
# its key goes into AUPHONIC_API_KEY inside the wrapper process only. The
# secrets are owned by jonathan because the tools are launched from the shell,
# not as systemd units.
{ config, pkgs, lib, ... }:
{
  age.secrets.fish-audio-api-key = {
    rekeyFile = ../../secrets/fish-audio-api-key.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };

  # For `tts-tool clone --enhance auphonic`: Auphonic removes breath and mouth
  # noise from mic samples before they reach Fish's `voices.create`.
  age.secrets.auphonic-api-key = {
    rekeyFile = ../../secrets/auphonic-api-key.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };

  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "tts-tool";
      # auphonic-cli for clone's `--enhance` (default on); tts-tool falls back to raw
      # bytes when the binary or AUPHONIC_API_KEY is missing.
      runtimeInputs = [ pkgs.tts-tool pkgs.auphonic-cli ];
      text = import ../../lib/script.nix ./tts-tool.sh {
        path = config.age.secrets.fish-audio-api-key.path;
        path2 = config.age.secrets.auphonic-api-key.path;
      };
    })
    (pkgs.writeShellApplication {
      name = "prose-decorate";
      runtimeInputs = [ pkgs.prose-decorate ];
      text = import ../../lib/script.nix ./prose-decorate.sh {
        path = config.age.secrets.anthropic-api-key.path;
      };
    })
    pkgs.substack-url-tool
  ];
}
