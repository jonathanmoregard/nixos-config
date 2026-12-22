# API-based channels for the blog style-detector ensemble, beside the local
# stylometric detector (~/.claude/skills/brand-copy/style-detector.py):
# StyleDistance embedding similarity (HF, hf-token) and Fast-DetectGPT-lite
# perplexity (Fireworks, fireworks-api-key). To switch the perplexity provider,
# change FASTDETECT_COMPLETIONS_URL and FASTDETECT_MODEL in
# blog-style-neural.sh and the key.
#
# The consumer is a user-launched script, so the wrapper reads the agenix
# secrets at exec time into this process's environment only.
{ config, pkgs, lib, ... }:
{
  age.secrets.fireworks-api-key = {
    rekeyFile = ../../secrets/fireworks-api-key.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };
  age.secrets.hf-token = {
    rekeyFile = ../../secrets/hf-token.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };

  environment.systemPackages = [
    (pkgs.writeShellApplication {
      name = "blog-style-neural";
      runtimeInputs = [ pkgs.python3 ];
      # The detector script lives in ~/.claude, outside Nix. It reads the perplexity
      # key from DEEPINFRA_API_KEY, its provider-agnostic name. Each channel skips
      # when its key file is unreadable.
      text = import ../../lib/script.nix ./blog-style-neural.sh {
        path = config.age.secrets.fireworks-api-key.path;
        path2 = config.age.secrets.hf-token.path;
      };
    })
  ];
}
