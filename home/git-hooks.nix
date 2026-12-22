{ lib, pkgs, config, ... }:
# core.hooksPath (home/jonathan.nix) gives every repo one shared
# ~/.config/git/hooks, so only one module can own pre-push. This one renders it
# from homeGitHooks.prePush (matched on the repo toplevel) and prePushAll
# (every repo). The hook exits 0, so a failing body never blocks the push.
let
  cfg = config.homeGitHooks;

  entryBlock = e: ''
    # ${e.name}
    if [ "$toplevel" = "${e.repoPath}" ]; then
      ${e.body}
    fi
  '';

  allBlock = e: ''
    # ${e.name} (every repo)
    ${e.body}
  '';

  hookText = ''
    #!/usr/bin/env bash
    # Global pre-push hook. Dispatches on repo toplevel. Never blocks
    # the push — every body runs || true and the hook exits 0.
    # $1 = remote name, $2 = remote URL; the ref list git sends on stdin
    # is kept in $refs for the bodies.
    refs="$(cat)"
    toplevel="$(${pkgs.git}/bin/git rev-parse --show-toplevel 2>/dev/null)"
    ${lib.concatMapStringsSep "\n" entryBlock cfg.prePush}
    ${lib.concatMapStringsSep "\n" allBlock cfg.prePushAll}
    exit 0
  '';
in
{
  options.homeGitHooks.prePush = lib.mkOption {
    description = ''
      Dispatch entries for the shared global pre-push hook.
      Each entry runs when a push originates from repoPath.
    '';
    default = [ ];
    type = lib.types.listOf (lib.types.submodule {
      options = {
        name = lib.mkOption {
          type = lib.types.str;
          description = "Short identifier used in the hook comment.";
        };
        repoPath = lib.mkOption {
          type = lib.types.str;
          description = ''
            Absolute path (may contain $HOME) matched against
            `git rev-parse --show-toplevel`.
          '';
        };
        body = lib.mkOption {
          type = lib.types.lines;
          description = ''
            Bash body executed when repoPath matches. Should end each
            command with `|| true` — the outer hook exits 0 regardless,
            but non-zero mid-body without `|| true` still short-circuits
            later lines under `set -e` (not set here, but keep the
            convention).
          '';
        };
      };
    });
  };

  options.homeGitHooks.prePushAll = lib.mkOption {
    description = ''
      Bodies that run on every push from any repo, after the per-repo
      dispatches. "$1"/"$2" are the remote name/URL and $refs holds the
      `<local ref> <local sha> <remote ref> <remote sha>` lines.
    '';
    default = [ ];
    type = lib.types.listOf (lib.types.submodule {
      options = {
        name = lib.mkOption { type = lib.types.str; };
        body = lib.mkOption { type = lib.types.lines; };
      };
    });
  };

  config = lib.mkIf (cfg.prePush != [ ] || cfg.prePushAll != [ ]) {
    home.file.".config/git/hooks/pre-push" = {
      executable = true;
      text = hookText;
    };
  };
}
