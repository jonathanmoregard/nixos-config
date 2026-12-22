{ pkgs, lib, ... }:
{
  imports = [ ./nixos/nix-gc.nix ];

  # `nixpkgs.config.allowUnfree` and `nixpkgs.overlays` are set in flake.nix,
  # where pkgs is built: here they would conflict with the read-only pkgs the
  # tests inject (tests/lib/common.nix).

  environment.systemPackages = with pkgs; [
    claude-code
    codex          # OpenAI Codex CLI
    coderabbit-cli # coderabbit — security-tier review pass (claude-config artl)
    sandbox-runtime # srt — bubblewrap sandbox with Unix-socket seccomp filtering
    git
    gh
    ripgrep        # rg — fast grep, respects .gitignore
    fd             # find replacement
    jq             # JSON query/transform
    curl
    wget
    cachix

    yq-go          # YAML/JSON/XML query (Mike Farah)
    fzf            # fuzzy finder
    miller         # mlr — awk/sed/cut/join for CSV/TSV/JSON

    xxd            # hex dump + reverse
    hexyl          # colored hex viewer
    # base64, od, stat and basenc come with coreutils.

    file           # identify file type via magic bytes
    eza            # modern ls
    bat            # cat with syntax highlight + git
    tree           # recursive dir listing

    ncdu           # curses disk usage
    dust           # intuitive du
    duf            # better df

    htop
    lsof
    strace

    xh             # rust httpie clone — smaller than httpie
    dnsutils       # provides dig / nslookup / host
    mtr            # traceroute + ping combined
    socat          # bidirectional data relay
    passt          # pasta — user-mode network namespace for the Claude `confined` jail
    netcat         # nc

    zip
    unzip
    zstd
    xz

    delta          # syntax-highlighted git/diff viewer

    tealdeer       # binary: tldr
    entr           # run commands when files change
    just           # command runner (make without build-system baggage)
    direnv         # per-directory env vars
    hyperfine      # CLI benchmarking
  ];

  # home-manager's default 5m TimeoutStartSec is too short for jonathan's
  # activation on CI's nested-KVM VM. mkForce because home-manager sets it at
  # normal priority. tests/base.nix asserts this value.
  systemd.services.home-manager-jonathan.serviceConfig.TimeoutStartSec =
    lib.mkForce "20min";

  # Scheduled GC lives in ./nixos/nix-gc.nix so tests/nix-gc.nix boots the exact
  # policy.
  nix.optimise = {
    automatic = true;
    dates = [ "Wed 04:15" ];
  };

  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];

    # Below min-free during a build, collect garbage until max-free is available;
    # the gap keeps collections from repeating.
    min-free = lib.mkDefault (50 * 1024 * 1024 * 1024);
    max-free = lib.mkDefault (75 * 1024 * 1024 * 1024);

    # CI pushes to the jonathanmoregard cache (.github/workflows/ci.yml, gate.yml).
    # nix prepends cache.nixos.org; trusted-public-keys is additive.
    substituters = [
      "https://jonathanmoregard.cachix.org"
      "https://codex-cli.cachix.org"
    ];
    trusted-public-keys = [
      "jonathanmoregard.cachix.org-1:dx2ddtW26xQClPgpJYu0ba6B3n/2FGGLw96vpREEw7w="
      "codex-cli.cachix.org-1:1Br3H1hHoRYG22n//cGKJOk3cQXgYobUel6O8DgSing="
    ];
  };
}
