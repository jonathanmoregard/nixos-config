# Unprivileged claude-agent-N users for AI agents working in worktrees: no
# wheel, no gh token, no privileged group. jonathan's `gh` authenticates as an
# admin, so an agent running as jonathan could approve its own PR. Agents get
# group access to the shared worktree root and push with their own repo:write
# SSH key; the `gh` wrapper (home/jonathan.nix) is on jonathan's PATH only.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.claudeAgentUsers;

  agentUser = n: let name = "claude-agent-${toString n}"; in {
    isNormalUser = true;
    # Pinned for reproducible installs; see uidBase.
    uid = cfg.uidBase + n;
    description = "AI agent ${name} — unprivileged worker";
    group = "claude-agents";
    extraGroups = [ ];   # explicitly no wheel, no docker, no anything
    home = "/home/${name}";
    createHome = true;
    shell = pkgs.bashInteractive;
  };
in
{
  options.services.claudeAgentUsers = {
    enable = lib.mkEnableOption "dedicated unprivileged users for AI agents";

    count = lib.mkOption {
      type = lib.types.ints.between 1 9;
      default = 3;
      description = "Number of claude-agent-N users (matches concurrent VM lanes).";
    };

    uidBase = lib.mkOption {
      type = lib.types.int;
      default = 1000;
      description = ''
        claude-agent-N gets uid uidBase + N. The default puts the agents
        right after jonathan's 1000. A host whose agents already exist at
        other uids sets this to match (NixOS never rewrites a live uid).
      '';
    };

    sharedWorktreeRoot = lib.mkOption {
      type = lib.types.str;
      default = "/home/jonathan/Repos/nixos-config-worktrees";
      description = "Worktree root, group-readable to claude-agents.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.claude-agents = { };

    # mkMerge: the generated agent users and jonathan's extraGroups both define
    # users.users.
    users.users = lib.mkMerge [
      (lib.listToAttrs (map (n: {
        name = "claude-agent-${toString n}";
        value = agentUser n;
      }) (lib.range 1 cfg.count)))
      { jonathan.extraGroups = [ "claude-agents" ]; }
    ];

    # Agents may create and edit under the shared worktree root; the bare repo
    # stays jonathan's, readable through the group.
    #
    # SystemAccount=true keyfiles keep agents off the LightDM greeter, which reads
    # AccountsService and would list UIDs ≥ 1000 as humans. Dir modes mirror what
    # accounts-daemon creates; f+ rewrites the keyfiles every boot in case the
    # daemon normalises them.
    systemd.tmpfiles.rules = [
      "d ${cfg.sharedWorktreeRoot} 0775 jonathan claude-agents - -"
      "d /var/lib/AccountsService 0775 root root - -"
      "d /var/lib/AccountsService/users 0700 root root - -"
    ] ++ map (n:
      "f+ /var/lib/AccountsService/users/claude-agent-${toString n} 0600 root root - [User]\\nSystemAccount=true\\n"
    ) (lib.range 1 cfg.count);
  };
}
