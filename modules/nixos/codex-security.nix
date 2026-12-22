{
  # Codex documents hooks as advisory (timeouts, crashes and malformed output can
  # fail open), so the native permission profile is a system requirement, not
  # something user or project config opts into. It holds for `codex exec`; for
  # `codex sandbox` only with --include-managed-config, though inside a confined
  # sandbox the inherited seccomp filter and mounts still hold. `codex exec
  # resume` and the TUI are unmeasured.
  #
  # User config selects the default profile but must not duplicate its
  # definition; Codex rejects duplicate managed and loaded profile names.
  environment.etc."codex/requirements.toml".text = ''
    default_permissions = "repos_dev"
    # Permit explicit approval prompts (including MCP writes). User config
    # still defaults to never; the managed permission profiles remain enforced.
    allowed_approval_policies = ["never", "on-request"]
    allow_managed_hooks_only = true

    [allowed_permission_profiles]
    repos_dev = true
    repos_readonly = true

    [permissions.repos_dev]
    description = "Repository development with protected Git metadata"
    extends = ":workspace"

    [permissions.repos_dev.workspace_roots]
    "/home/jonathan/Repos" = true
    "/home/jonathan/worktrees" = true

    [permissions.repos_dev.filesystem]
    "/home/jonathan/.local/state/ai-router" = "write"

    # Selectable read-only profile for delegated review jobs (ai-router
    # `delegate --sandbox read-only`). With profiles active, Codex ignores
    # `--sandbox read-only` and runs default_permissions, i.e. repos_dev
    # (workspace-write over ~/Repos and ~/worktrees). Select this with
    # `-c default_permissions="repos_readonly"` on `codex exec` AND on
    # `codex exec resume` (a resume without it falls back to repos_dev).
    # No write roots; :read-only has no network.
    [permissions.repos_readonly]
    description = "Read-only review: no write roots, no network"
    extends = ":read-only"

    [features]
    hooks = true
  '';

  # Keep Claude Code's session back-channel out of the environment Codex hands
  # its commands: a process holding both CLAUDE_CODE_MESSAGING_SOCKET and
  # CLAUDE_CODE_MESSAGING_TOKEN can drive the Claude session that spawned it,
  # and a Claude session running `codex exec` passes its whole environment down.
  # The adversary is prompt injection reaching the Codex agent. Defence in depth:
  # Codex's sandbox already refuses the connect, but a sandbox of the same kind
  # has failed open here (overlays/sandbox-runtime.nix), and Codex's defaults
  # drop neither variable.
  #
  # Patterns are globs, not regexes: `CLAUDE_CODE_MESSAGING_.*` matches nothing.
  # ignore_default_excludes = false keeps Codex's default patterns as well.
  environment.etc."codex/config.toml".text = ''
    [shell_environment_policy]
    ignore_default_excludes = false
    exclude = ["CLAUDE_CODE_MESSAGING_*"]
  '';
}
