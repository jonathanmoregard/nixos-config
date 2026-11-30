# A Claude Code config directory used only by sessions VSCodium starts.
#
# WHY A SEPARATE CONFIG DIRECTORY
#
# The ask was Codium-scoped skills and a Codium-scoped CLAUDE.md. Neither is
# expressible in the one shared `~/.claude`: skills are discovered from a
# directory, not selected per session, and CLAUDE.md is global. A SessionStart
# hook injecting markdown as `additionalContext` gets the prose half and never
# the skills, and buries an editor concern in a hook.
#
# `CLAUDE_CONFIG_DIR` is the real seam, and it is the extension's own. Every
# entry of `claudeCode.environmentVariables` is copied into the spawned
# process's environment EXCEPT that one, which the extension pulls out, checks
# is an absolute path, and applies separately (`$91`/`e71` in extension.js,
# 2.1.311). home/vscodium.nix declares it, so it is as permanent as the rest
# of the editor's settings.
#
# WHAT THAT COSTS, AND WHAT IS LINKED BACK
#
# Claude reads EVERYTHING from the config directory, so relocating it silently
# drops whatever is not re-provided. Measured on this host rather than assumed
# (a probe run of `claude -p` against a hand-built directory):
#
#   - the ~110 user-scope skills in ~/.claude/skills are NOT inherited. A
#     relocated directory saw only plugin and built-in skills.
#   - the 8 local MCP servers are NOT inherited: `.claude.json` is the config
#     directory's, so a relocated one started with only the account-level
#     claude.ai servers and none of aggregator, github, research-agent,
#     git_broker, gdocs-review, klaffat-app-runner, home-assistant, reddit.
#   - permissions and hooks ARE kept by linking settings.json, and they keep
#     working: the hook commands are $HOME-anchored absolute paths, so they do
#     not move with the config directory. A denied command was refused by
#     deny-hints in the relocated directory exactly as in a terminal session.
#     That is the "global security still applies" requirement, and it holds by
#     linking one file.
#   - a CLAUDE.md there loads, and its `@`-imports resolve, which is what lets
#     the Codium file extend the global rules instead of replacing them.
#
# WHY THE DIRECTORY IS WRITABLE AND NOT A STORE PATH
#
# Claude writes `.claude.json`, `projects/`, `sessions/`, `session-env/`,
# `backups/`, `plugins/` and `.last-cleanup` into it. A store symlink farm
# would be read-only at exactly the paths it needs to write, so this is an
# activation script over a real directory under $XDG_STATE_HOME — whose
# semantics are the durability spec here, the same reading home/vscodium.nix
# already relies on: survives reboot, survives deploy, gone on a fresh
# install.
#
# The writability is also the point, not a concession. A real directory
# dropped into `skills/` is left alone by activation, so a skill written
# mid-session outlives every deploy and can be promoted into
# home/claude-codium/skills later. Two layers, and the difference between
# them is only durability: declared here is reviewed and survives a
# reinstall, written live is immediate and survives everything short of one.
#
# `nixos-drift-analyzer` reports the live layer (home/drift-analyzer.nix), so
# a skill or a note left here surfaces as a promotion queue rather than
# becoming permanent by going unnoticed.
{ config, pkgs, lib, ... }:

let
  live = "${config.home.homeDirectory}/.claude";
  codiumDir = "${config.home.homeDirectory}/.local/state/claude-codium";

  # Where skills come from, in precedence order: the shared ~/.claude/skills,
  # then the Codium-only ones declared in this repo, which therefore shadow a
  # same-named global skill. Declaring one here is a deliberate act, so it is
  # the one that should win.
  #
  # Both are scanned by the SAME loop at activation rather than one list being
  # expanded at evaluation. The evaluation-time version read this directory
  # with builtins.readDir and emitted a second, near-identical loop over the
  # names it found — and since no Codium-only skill is declared yet, that
  # second loop was unreachable, so the first skill ever added here would have
  # been the first thing to run it.
  # Named separately because the sweep needs to tell THIS generation's
  # declared source from an older one's: the store path changes whenever the
  # directory's contents do, so "a child of this path" means "declared now".
  declaredSkills = ./claude-codium/skills;

  skillSources = [ "${live}/skills" declaredSkills ];

  codiumClaudeMd = ./claude-codium/CLAUDE.md;

  # A real file rather than an inline writeText because home/drift-analyzer.nix
  # compares local.md against it to decide whether there are notes worth
  # promoting. Two copies of this text would make an edit here read as drift
  # on every host until the analyzer's copy caught up.
  codiumLocalSeed = ./claude-codium/local-seed.md;

  # Entries linked straight back at ~/.claude, with the reason each one has to
  # be. `settings.json` carries permissions and every hook; `.credentials.json`
  # is the OAuth material; `agents` holds the pinned role agents the global
  # CLAUDE.md dispatches by name; `commands` the slash commands.
  linkedFromLive = [ "settings.json" ".credentials.json" "agents" "commands" ];
in
{
  # Not home.file: every one of these lands inside a directory Claude also
  # writes to, and home.file would fight it over ownership of the parent.
  # entryAfter writeBoundary per the home-manager convention for anything
  # that mutates $HOME.
  #
  # The skills loop reads ~/.claude/skills, which on this host is populated
  # by claude-runtime-links.service — a separate unit, so the DAG does not
  # order against it. A run where that mount is absent loses the inherited
  # links, whose targets went with it, and the next activation re-links them;
  # what such a run cannot lose is the live or the declared half, because a
  # link is only ever swept on the evidence of its own target. See the sweep
  # below.
  home.activation.claudeCodiumConfig =
    lib.hm.dag.entryAfter [ "writeBoundary" ] (import ../lib/script.nix ./activation-claude-codium-config.sh {
      codiumDir = lib.escapeShellArg codiumDir;
      live = lib.escapeShellArg live;
      linkedFromLive = lib.escapeShellArgs linkedFromLive;
      claude_json = lib.escapeShellArg "${config.home.homeDirectory}/.claude.json";
      codiumClaudeMd = codiumClaudeMd;
      codiumLocalSeed = codiumLocalSeed;
      declaredSkills = lib.escapeShellArg "${declaredSkills}";
      skillSources = lib.escapeShellArgs skillSources;
    });
}
