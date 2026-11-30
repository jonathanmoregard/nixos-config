# home/dcg.nix — dcg on PATH, its config wired to the tracked copy in
# ~/.claude, and an activation-time check that the wiring actually holds.
#
# `dcg` (overlays/dcg.nix) is the first and richest deny layer the Claude
# Code guard stack consults before running a shell command. It was
# previously `cargo install`ed into ~/.local/bin on the old Linux Mint
# box, with ~/.config/dcg/config.toml hand-symlinked to ~/.claude/dcg.toml.
# The Mint → NixOS migration dropped both. Nothing failed loudly, because
# the consumer treats "dcg missing" as "nothing to block" — so the guard
# was inert for months and the loss surfaced only when someone went
# looking. Declaring the package here makes the binary part of the system
# closure: it can no longer disappear without a diff.
#
# WHY mkOutOfStoreSymlink RATHER THAN `home.file.…text` OR `.source`
#
# The pattern list in ~/.claude/dcg.toml is edited by hand, often, while
# reasoning about a command that just got blocked. A store copy would
# freeze it: every edit would need a rebuild before it took effect, and
# an edit made without one would appear to do nothing. mkOutOfStoreSymlink
# points ~/.config/dcg/config.toml at the live file in the ~/.claude repo,
# so edits take effect on the next dcg invocation while the LINK itself
# stays declarative — the thing the migration lost was the link, not the
# file.
#
# dcg's own config-trust policy permits this: only automatically
# discovered project configs (`.dcg.toml`) and the system layer
# (/etc/dcg/config.toml) are opened O_NOFOLLOW. The user layer
# ($XDG_CONFIG_HOME/dcg/config.toml) is `ConfigSource::Untrusted`, which
# follows symlinks by design — "selecting an explicit path is itself the
# trust decision" (upstream src/config.rs).
#
# WHY THE LINK IS NOT ALLOWED TO DANGLE
#
# An earlier revision of this file shrugged a dangling link off as
# harmless — "dcg simply falls back to its built-in packs". Measured
# against v0.12.5, that fallback is the whole defect. With the target
# absent or unreadable, dcg runs to completion, exits 0, and drops the
# ENTIRE user layer:
#
#   curl -X DELETE https://example.com/x  → PERMITTED, stdout empty,
#                                           stderr EMPTY, exit 0
#   rm -rf /                              → still denied (core.filesystem)
#
# So the guard looks alive and answers correctly on the famous command
# while every destructive-HTTP rule is gone, and there is not one byte of
# diagnostic anywhere: dcg's parse-error warnings (src/config.rs:4001,
# :4016) are on the TOML-parse branch only; a read failure has no warning
# path at all. And the state is reachable in normal operation — this host
# does NOT auto-clone ~/.claude (see home/jonathan-linux.nix), so a fresh
# host boots straight into it, and claude-pull can delete the file later.
#
# The activation hooks below close that. There are two arms, and the split
# is about whether there is operator content to lose:
#
#   TARGET ABSENT  → seed ./dcg-fallback.toml at the target, announce it
#                    three ways (see "TELLING THE OPERATOR" below).
#                    Nothing is overwritten (the seed only ever runs when
#                    the path does not exist), the guard comes up ARMED
#                    rather than silently disarmed, and every deny the
#                    fallback issues names itself in its reason text.
#   TARGET STALE   → the target is still byte-for-byte the fallback an
#                    earlier activation seeded, and ./dcg-fallback.toml has
#                    changed since: refresh it in place and announce that
#                    too. Only ever overwrites this module's own bytes —
#                    see "WHY A SEEDED TARGET IS REFRESHED" below.
#   TARGET BROKEN  → fail activation, quoting dcg's own parse error.
#                    (unreadable, dangling, malformed TOML) A malformed
#                    dcg.toml today produces `Warning: Failed to parse
#                    config file …` on the STDERR OF A PRETOOLUSE HOOK,
#                    which Claude Code discards — so it reaches nobody
#                    while every override silently stops applying. We must
#                    not rewrite the operator's file to repair it, so the
#                    only honest move left is to refuse to finish.
#
# WHY "SEED" AND NOT "HARD-FAIL" ON THE ABSENT CASE
#
# Hard-failing both arms is simpler and was considered. It was rejected
# because ~/.claude is deliberately not auto-cloned: a first
# `nixos-rebuild switch` on a fresh host would then fail activation, and
# the obvious way out of a failing bootstrap is to comment this module
# out — which lands you back at "the guard is off and nobody notices",
# by a shorter road. Seeding keeps first boot working AND armed. The
# BROKEN arm cannot brick a bootstrap by construction: it requires the
# file to already exist, so it can only ever fire on a host where someone
# hand-edited it.
#
# WHY A SEEDED TARGET IS REFRESHED, AND HOW IT KNOWS IT IS ALLOWED TO
#
# The seed arm fires only on an ABSENT target, which leaves a hole exactly
# where this module is least able to afford one. Edit ./dcg-fallback.toml,
# rebuild a host that is still running the seeded copy, and:
#
#   - the seed arm does not fire, because the target exists, so the bytes
#     on disk stay the OLD fallback; and
#   - the `cmp` that decides the marker runs against the NEW store path,
#     fails, and takes the "the operator's own file is in force" branch —
#     deleting the marker and silencing the notification.
#
# The host therefore stops reporting that it is running the fallback while
# it is still running one, and not even the current one. Every channel
# under "TELLING THE OPERATOR" goes quiet at once, and it takes a routine
# edit to a tracked file to get there. That is the silent-degradation shape
# this whole module exists to make unreachable, so it cannot be left in it.
#
# What makes the refresh safe is `fallback_sha256` in the marker: it
# records the CONTENT hash of the fallback that was seeded, so a target
# that still hashes to it has not been touched since — there is provably
# nothing of the operator's to lose, and the write replaces this module's
# own bytes with this module's own bytes. A target hashing to anything else
# is theirs (their real list, or the seed with a line added), is never
# rewritten, and clears the marker exactly as before. The refusal to repair
# the operator's file is unchanged; what changed is that "the file is the
# operator's" is now a measurement rather than an assumption made from the
# path existing.
#
# The store path alone could not carry this. `fallback_source` answers
# "which file", which the edit makes unanswerable — the old path may be
# garbage-collected, and a host holding the old copy has nothing left to
# compare against. A hash does not go stale.
#
# The marker is the only provenance store, deliberately. It already means
# "the target IS the fallback"; the refresh needs "…and it is THAT
# fallback", one field further. A second state file would be a second thing
# to keep in step and a second thing to lose. Deleting the marker by hand
# therefore forfeits the refresh — the next activation cannot tell a seeded
# target from a hand-written one and so leaves it alone, which is the safe
# direction, and the marker's contract already says it is written and
# removed only here.
#
# WHY THE CHECK IS SPLIT ACROSS TWO ACTIVATION ENTRIES
#
# `dcgConfigState` seeds and records; `dcgConfigVerdict` is the only one
# that can exit 1, and it runs after EVERY other activation entry.
#
# That split is not cosmetic. Home-manager inlines all activation entries
# into a single `set -eu` bash script, and hm.dag breaks ties between
# same-dependency entries by attribute name — so the previous single
# `entryAfter [ "linkGeneration" ]` entry (`dcgConfigArmed`) sorted ahead
# of eight later steps. Measured in the GENERATED `activate` script, not
# inferred from the DAG: `dcgConfigArmed` was step 8 of 16, followed by
# `installPackages`, `dconfSettings`, `ensureClaudeLogsDir`,
# `installCalibrePlugins`, `installCrontab`, `kittyReloadConfig`,
# `onFilesChange` and `reloadSystemd`. Its `exit 1` killed all eight —
# including the crontab reinstall whose entire reason for existing is that
# skipping it leaves the live crontab silently stale (see the comment above
# `installCrontab` in home/jonathan-linux.nix), and including
# `reloadSystemd`, which is how changed user units reach systemd at all.
#
# A guard whose firing breaks unrelated machinery is a guard the operator
# learns to comment out, which converts a loud failure into a permanent
# silent one — the exact trade this module exists to refuse. So the verdict
# entry declares `entryAfter` on every other activation entry by name,
# computed from `config.home.activation` rather than hand-listed, so a
# module added later cannot quietly sort after it. Everything that can be
# applied gets applied; only the final "this generation is good" is
# withheld. The unit still fails, `nixos-rebuild switch` still reports it,
# and nixos-deploy still poisons the SHA.
#
# TELLING THE OPERATOR THAT THE FALLBACK IS IN FORCE
#
# The seeded state is the dangerous-quiet one: the host is armed, but with
# a strictly weaker rule set than the operator believes is loaded. On
# NixOS, home-manager activation runs inside `home-manager-jonathan.service`
# and `nixos-rebuild` does not stream unit logs — so a banner on stderr
# lands in `journalctl` and nowhere else, i.e. in front of nobody. Three
# channels, because each one covers the others' blind spot:
#
#   1. the stderr banner            → the record, for whoever reads the log
#   2. a desktop notification       → the human, at the moment it happens
#      (critical urgency, same channel ~/.claude/hooks/harness-tripwire.py
#      uses; best-effort — a headless or pre-login activation has no bus,
#      and that must never fail the rebuild)
#   3. a marker FILE                → the agent, at every session start
#
# Channel 3 is the durable one, and it is a cross-repo contract. Written
# and removed only here; read by the session-start guard-health hook in
# the ~/.claude repo, which this flake cannot edit.
#
#   PATH    $XDG_STATE_HOME/dcg/fallback-active.json
#           = /home/<user>/.local/state/dcg/fallback-active.json
#           (userspace state, deliberately NOT under ~/.claude — that tree
#           is Claude Code's own config/state surface and is a protected
#           path for the agent, so a marker there would be unwritable by
#           activation and unreadable-without-prompting by the hook.)
#
#   ABSENT  The dcg user layer is the operator's own file — or activation
#           has never run on this host. Both are "not the fallback".
#
#   PRESENT As of `observed_at`, the file at `target` was byte-identical
#           to `fallback_source`, i.e. the guard is running nixos-config's
#           bootstrap fallback and the operator's real pattern list is NOT
#           loaded. A reader wanting a fresher answer than `observed_at`
#           re-runs the same test: `cmp -s <target> <fallback_source>`.
#
#   FORMAT  A single JSON object, written atomically (temp + rename):
#             { "schema":          1,
#               "component":       "dcg",
#               "state":           "fallback-active",
#               "target":          "/home/<user>/.config/dcg/config.toml",
#                                  # the dcg user layer, i.e. the path dcg
#                                  # loads and `dcg config` reports — not the
#                                  # file behind it (~/.claude/dcg.toml, which
#                                  # post-cutover is normally a link into a
#                                  # read-only mount). cmp/sha256sum follow
#                                  # the link, so the claim below re-runs as-is.
#               "fallback_source": "/nix/store/…-dcg-fallback.toml",
#               "fallback_sha256": "e55b…",  # sha256 of that file, base16
#               "observed_at":     "2026-08-24T09:11:22Z",   # UTC, ISO-8601
#               "remedy":          "<one-line fix instruction>" }
#
#           `fallback_sha256` lets a reader re-run the marker's claim with
#           `sha256sum <target>` alone, without needing `fallback_source`
#           to still exist — a store path can be garbage-collected, a hash
#           cannot. Activation reads it back on the NEXT run to decide
#           whether a seeded target may be refreshed in place; see "WHY A
#           SEEDED TARGET IS REFRESHED" above.
#
#   SCHEMA  `schema` is bumped on any incompatible change. A reader that
#           does not recognise the value must treat the file as "fallback
#           possibly active" and warn — never as "unparseable, therefore
#           fine". Unreadable/garbled is the same: warn. The whole point of
#           the marker is that silence means healthy, so anything that is
#           not a confident "healthy" has to be noisy.
#
#   REFRESH Rewritten on every activation that finds the fallback in force
#           (so `observed_at` tracks reality and the notification re-fires
#           until it is fixed), and deleted on the first activation that
#           finds it is not. It is never left behind to go stale by design.
#           A fallback that CHANGED in the repo still counts as in force:
#           the target is refreshed first and the marker rewritten against
#           the new content, so the record never downgrades to "not the
#           fallback" merely because the seed moved.
#
# WHAT THIS DOES NOT COVER
#
# The window between a deletion and the next activation. Nothing on the
# host side can close that — it is a runtime property. The consumer-side
# hook is what closes it, by verifying the user layer actually loaded and
# denying when it did not (`dcg config --format json`, `.config_sources[]
# | select(.level == "user") | .status`, which is exactly what the check
# below reads).
{ config, lib, pkgs, ... }:

let
  # The out-of-store link target: the hand-edited pattern list in the
  # .claude repo. Single source for the link, the seed and the check, so
  # the three cannot drift onto different paths.
  claudeConfig = "${config.home.homeDirectory}/.claude/dcg.toml";

  # The seed, as a store path. Named once so the marker's
  # `fallback_source` field and the `install` that writes it cannot
  # disagree about which file "the fallback" means.
  fallbackSource = ./dcg-fallback.toml;

  # The seed's CONTENT, as a hash. The store path above answers "which
  # file", which stops being a useful question the moment the file is
  # edited: the path moves, and a host still holding the old copy has no
  # way to recognise it. The hash is what survives that, so it is what the
  # marker records and what the refresh arm compares against on the next
  # activation. `builtins.hashFile "sha256"` emits lowercase base16, which
  # is exactly `sha256sum`'s first field — the two are compared directly.
  fallbackSha = builtins.hashFile "sha256" fallbackSource;

  # Cross-repo contract file — see "TELLING THE OPERATOR" above for the
  # full reader contract. Literal path rather than `config.xdg.stateHome`
  # because the reader lives in another repo and needs a path it can hard-
  # code; the two agree under the XDG default.
  fallbackMarker =
    "${config.home.homeDirectory}/.local/state/dcg/fallback-active.json";

  # The dcg USER LAYER: the path dcg itself loads and names in `dcg config`
  # (`.config_sources[] | select(.level == "user") | .path`). Named once so the
  # link below and the marker's `target` cannot drift apart.
  userLayerRel = ".config/dcg/config.toml";
  userLayer = "${config.home.homeDirectory}/${userLayerRel}";

  # NEVER instruct a clone over ~/.claude here. This string is read by an
  # operator whose dcg.toml is missing. After the runtime-projection cutover
  # ~/.claude is a symlink farm over a read-only bind of the claude-config
  # DEPLOY clone (modules/nixos/claude-runtime-deploy.nix), and
  # ~/Repos/claude-config is a dev checkout nothing reads at runtime — so
  # neither a clone into ~/.claude nor a `git checkout` in the dev tree
  # restores anything that dcg loads.
  #
  # What the marker actually means on a projected host: ~/.claude/dcg.toml was
  # ABSENT at activation (the links unit had not run yet, or swept the link
  # because the deployed runtime/ lost dcg.toml), so the seed planted a real
  # file where the link belongs, and claude-runtime-links now reports it
  # "exists and is not a symlink; left alone". The fix is the operator step
  # tests/base.nix performs to finish a cutover: make sure the projection
  # carries dcg.toml, remove the seeded copy (safe: the marker exists only
  # while it is byte-identical to the fallback), and let the links unit put
  # the link back. The pre-projection branch is kept for hosts whose
  # ~/.claude is still the flat checkout.
  #
  # Carries shell commands in backticks, so it must NEVER be spliced raw into
  # the activation script: inside double quotes bash runs each backticked span
  # as a command substitution — executing the remedy during activation and
  # writing the empty leftovers into the marker. It reaches the script only as
  # `dcgRemedy`, through lib.escapeShellArg.
  # ORDER MATTERS, and the seeded copy is MOVED rather than removed.
  #
  # The projection is proved to serve a replacement BEFORE the seed is taken
  # out of the way, because the two failures compound: #394 measured that a
  # bind mount whose source directory was replaced stays `mountpoint`-green
  # while serving nothing, and that starting claude-runtime-deploy does NOT
  # re-bind it — only restarting the mount unit does. An operator who dropped
  # the seed first on such a host would be left with no user layer at all,
  # which is a strictly worse state than the one this marker reports.
  #
  # And `mv`, not `rm`: the marker's contract says the seeded file is
  # byte-identical to the fallback, so removing it is defensible in theory,
  # but a cheap backup costs nothing and the one case where the contract is
  # wrong is exactly the case where deleting it is unrecoverable.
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

  # A dry run creates no files, so seeding would be a lie and validating
  # afterwards would report a state this run deliberately did not make.
  #
  # BOTH variables are tested. `DRY_RUN` is the live one (home-manager's
  # own CLI exports `DRY_RUN=1` and tests it with `[[ -v DRY_RUN ]]`);
  # `DRY_RUN_CMD` is derived from it and marked deprecated in home-manager's
  # generated activate script. Keying on the deprecated one ALONE — which
  # this hook used to do — means the day home-manager drops it, a
  # `dry-activate` starts seeding files and validating for real. Keying on
  # the live one alone would break in the mirror-image case. Either signal
  # is enough to skip, which is the safe direction: the failure mode of a
  # missed skip is writing a file during a dry run, while the failure mode
  # of a spurious skip is only a check deferred to the next real switch.
  notDryRun = ''[[ ! -v DRY_RUN && -z "''${DRY_RUN_CMD:-}" ]]'';
in
{
  home.packages = [ pkgs.dcg ];

  home.file.${userLayerRel}.source =
    config.lib.file.mkOutOfStoreSymlink claudeConfig;

  # ── Entry 1: seed, and record whether the fallback is in force ────────
  #
  # Runs after linkGeneration so ~/.config/dcg/config.toml already exists
  # and the state this records is the real, fully-linked one. Nothing here
  # can fail the activation; that is entry 2's job and entry 2's alone.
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

  # ── Entry 2: the verdict, and the only thing here that can exit 1 ─────
  #
  # `entryAfter` every other activation entry, computed rather than
  # hand-listed so a module added later cannot sort after it. hm.dag
  # tolerates names it does not know (topoSort's `before` predicate simply
  # never matches them), so this stays correct if an entry is removed.
  # `removeAttrs` on itself is what keeps it from depending on itself,
  # which hm.dag would report as a cycle.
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
