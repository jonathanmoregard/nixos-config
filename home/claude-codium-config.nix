# A Claude Code config directory used only by sessions VSCodium starts, so the
# editor gets its own skills and CLAUDE.md: skills are discovered per directory
# and CLAUDE.md is global, so neither can be scoped inside ~/.claude. The
# extension applies CLAUDE_CONFIG_DIR (an absolute path) from
# claudeCode.environmentVariables itself; home/vscodium.nix declares it.
#
# Claude reads everything from the config directory, so whatever is not provided
# again is lost: user-scope skills, the local MCP servers in .claude.json, and
# settings.json with its permissions and hooks. Those are linked back (the hook
# commands are $HOME-anchored, so they keep working), and CLAUDE.md here
# @-imports the global rules.
#
# The directory is real and writable under $XDG_STATE_HOME, not a store path:
# Claude writes .claude.json, projects/, sessions/ and more into it, and a skill
# written into skills/ mid-session outlives deploys. nixos-drift-analyzer
# (home/drift-analyzer.nix) reports that live layer as a promotion queue.
{ config, pkgs, lib, ... }:

let
  live = "${config.home.homeDirectory}/.claude";
  codiumDir = "${config.home.homeDirectory}/.local/state/claude-codium";

  # Named separately so the sweep can tell this generation's declared source
  # from an older one's: the store path changes with the directory's contents,
  # so "a child of this path" means "declared now".
  declaredSkills = ./claude-codium/skills;

  # Skill sources in precedence order: the shared ~/.claude/skills, then the
  # Codium-only ones declared here, which shadow a same-named global skill.
  # Both are scanned by the same loop at activation.
  skillSources = [ "${live}/skills" declaredSkills ];

  codiumClaudeMd = ./claude-codium/CLAUDE.md;

  # A real file, not writeText: home/drift-analyzer.nix compares local.md
  # against it, and a second copy of the text would read as drift.
  codiumLocalSeed = ./claude-codium/local-seed.md;

  # Linked straight back at ~/.claude: settings.json (permissions, hooks),
  # .credentials.json (OAuth), agents (the role agents the global CLAUDE.md
  # dispatches by name) and commands.
  linkedFromLive = [ "settings.json" ".credentials.json" "agents" "commands" ];
in
{
  # Not home.file: these land inside a directory Claude writes to, and
  # home.file would fight it over the parent. ~/.claude/skills comes from
  # claude-runtime-links.service, which the DAG does not order against; a run
  # without it loses only the inherited links, and the next activation
  # restores them.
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
