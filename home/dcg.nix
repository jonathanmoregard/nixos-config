# dcg on PATH, its user layer linked to ~/.claude/dcg.toml, and an activation
# check that the link holds. dcg is the first deny layer of the Claude Code
# guard stack, and its consumer treats "dcg missing" as "nothing to block".
#
# mkOutOfStoreSymlink, not a store copy: the hand-edited pattern list must take
# effect on the next dcg call. dcg follows symlinks for the user layer.
#
# With the target absent or unreadable, dcg exits 0 and silently drops the
# whole user layer, while its built-in packs still deny rm -rf /. A malformed
# file only warns on the stderr of a PreToolUse hook, which Claude Code
# discards. So:
#   absent -> seed ./dcg-fallback.toml and announce it. Failing instead would
#             break first boot on a fresh host, where ~/.claude is not cloned.
#   stale  -> the target still hashes to the marker's fallback_sha256 but the
#             fallback has changed: refresh it. Other content is never
#             rewritten.
#   broken -> fail activation, quoting dcg's own error.
#
# The verdict is its own entry, after every other one: home-manager inlines all
# entries into one `set -eu` script, so an earlier exit would skip unrelated
# steps such as reloadSystemd.
#
# While the fallback is in force, activation prints a banner, sends a desktop
# notification (best effort) and writes $XDG_STATE_HOME/dcg/fallback-active.json
# for the session-start guard-health hook in the ~/.claude repo. Not under
# ~/.claude, which is protected for agents. Activation rewrites the file while
# `target` is byte-identical to `fallback_source` and removes it otherwise, so
# it holds as of `observed_at`; its fields are the jq object in
# activation-dcg-config-state.sh, fallback_sha256 being base16 so that
# `sha256sum <target>` re-checks it after GC. A reader that does not know
# `schema` or cannot parse the file must warn.
#
# Not covered: the window between a deletion and the next activation. The
# consumer hook closes it by checking `dcg config --format json`.
{ config, lib, pkgs, ... }:

let
  # The hand-edited pattern list; one name for the link, the seed and the check.
  claudeConfig = "${config.home.homeDirectory}/.claude/dcg.toml";

  fallbackSource = ./dcg-fallback.toml;

  # The seed's content hash, which survives an edit that moves the store path.
  # builtins.hashFile emits lowercase base16, as sha256sum does.
  fallbackSha = builtins.hashFile "sha256" fallbackSource;

  # Literal rather than config.xdg.stateHome: the reader in another repo
  # hard-codes it; the two agree under the XDG default.
  fallbackMarker =
    "${config.home.homeDirectory}/.local/state/dcg/fallback-active.json";

  # The path dcg itself loads and names in `dcg config`.
  userLayerRel = ".config/dcg/config.toml";
  userLayer = "${config.home.homeDirectory}/${userLayerRel}";

  # Read by an operator whose dcg.toml is missing. Never instruct a clone over
  # ~/.claude: on a projected host it is a symlink farm over a read-only bind
  # of the deploy clone (modules/nixos/claude-runtime-deploy.nix), so a clone
  # restores nothing dcg loads. The projection is proved before the seed is
  # moved aside, because a bind mount whose source was replaced stays
  # mountpoint-green while serving nothing. `mv`, not `rm`, in case the seed
  # is not the fallback. The backticks are shell commands, so it reaches the
  # script only through lib.escapeShellArg (as dcgRemedy).
  remedy =
    "on a projected host (~/.claude/.projection-enabled exists): FIRST prove "
    + "the projection serves the real file — `head -1 ~/.claude/runtime/dcg.toml` "
    + "must succeed. If it does not, repair it before touching anything: "
    + "the bind mount is a per-path unit with an escaped name, so derive it "
    + "rather than guess — `unit=$(systemd-escape --path --suffix=mount "
    + "~/.claude/runtime)`, then `systemctl status \"$unit\" "
    + "claude-runtime-deploy.service` and `sudo systemctl restart \"$unit\"` if "
    + "its source is gone (the deploy re-binds nothing), or restore "
    + "runtime/dcg.toml on claude-config master and `sudo systemctl start "
    + "claude-runtime-deploy.service` if the tree itself lacks it. Only then "
    + "move the seeded copy aside — `mv ~/.claude/dcg.toml "
    + "~/dcg.toml.seed-backup && sudo systemctl restart "
    + "claude-runtime-links.service`. On a flat ~/.claude checkout: "
    + "`git -C ~/.claude checkout -- dcg.toml`. Then `sudo systemctl restart "
    + "home-manager-${config.home.username}.service` to re-check and clear "
    + "this marker, "
    + "and confirm with `dcg config --format json` that the user layer reads "
    + "`loaded`";

  # A dry run creates no files, so it neither seeds nor validates. Both
  # variables are tested: DRY_RUN is the live one, and DRY_RUN_CMD (derived,
  # deprecated) still counts. Either one skips, which is the safe direction.
  notDryRun = ''[[ ! -v DRY_RUN && -z "''${DRY_RUN_CMD:-}" ]]'';
in
{
  home.packages = [ pkgs.dcg ];

  home.file.${userLayerRel}.source =
    config.lib.file.mkOutOfStoreSymlink claudeConfig;

  # Entry 1, after linkGeneration so the recorded state is the fully linked one.
  # It never fails activation.
  home.activation.dcgConfigState = lib.hm.dag.entryAfter [ "linkGeneration" ] (import ../lib/script.nix ./activation-dcg-config-state.sh {
    claudeConfig = claudeConfig;
    fallbackSource = fallbackSource;
    fallbackSha = fallbackSha;
    fallbackMarker = fallbackMarker;
    userLayer = userLayer;
    remedy = lib.escapeShellArg remedy;
    notDryRun = notDryRun;
    jq = pkgs.jq;
    coreutils = pkgs.coreutils;
    diffutils = pkgs.diffutils;
    libnotify = pkgs.libnotify;
  });

  # Entry 2, the only one that can exit 1: after every other entry, computed
  # so a later module cannot sort after it. hm.dag ignores unknown names, and
  # removeAttrs keeps it from depending on itself, which would be a cycle.
  home.activation.dcgConfigVerdict = lib.hm.dag.entryAfter
    (lib.attrNames (removeAttrs config.home.activation [ "dcgConfigVerdict" ]))
    (import ../lib/script.nix ./activation-dcg-config-verdict.sh {
      claudeConfig = claudeConfig;
      notDryRun = notDryRun;
      coreutils = pkgs.coreutils;
      dcg = pkgs.dcg;
      jq = pkgs.jq;
    });
}
