# claude-egress-slice: runs interactive Claude Code sessions in an observed
# cgroup. modules/nixos/claude-egress-observe.nix binds an nftables logging rule
# (log only, never drop) to this slice.
#
# A shell function, not a wrapper package: home/jonathan.nix puts ~/.local/bin
# first on PATH so the self-updating native installer wins, and a package in the
# home-manager profile would never be reached. A VM test of such a wrapper passes
# anyway, since the VM has no native installer. The launch logic itself is
# home/claude-egress-launch.nix, which VSCodium spawns too.
#
# The definitions live here, not in home/jonathan.nix: initContent is a `lines`
# option, so this mkAfter block comes later and its claude()/claudee() win.
{ config, lib, pkgs, ... }:
let
  # Shared with home/vscodium.nix's claudeCode.claudeProcessWrapper.
  claudeEgressLaunch = import ./claude-egress-launch.nix { inherit pkgs; };
in
{
  # On PATH as well as used by store path, so tests/claude-egress.nix can run
  # the GUI launch path by hand (`claude-egress-launch --version`) without
  # VSCodium in the VM.
  home.packages = [ claudeEgressLaunch ];

  systemd.user.slices.claude-egress = {
    Unit = {
      Description = "Observed cgroup for interactive Claude Code sessions";
      Documentation = [ "https://github.com/jonathanmoregard/nixos-config" ];
    };
    Install.WantedBy = [ "default.target" ];
  };

  programs.zsh.initContent = lib.mkAfter ''
    # ── claude-egress (home/claude-egress-slice.nix) ──────────────────
    # Launches Claude Code inside claude-egress.slice so its egress (and
    # that of every MCP server it spawns, which are stdio children and
    # therefore inherit the cgroup) is observable. Redefines the
    # claude()/claudee() pair from home/jonathan.nix; `clear` and the
    # `--continue` policy are preserved verbatim — the policy itself
    # lives in `_claude_selects_session`, defined once in
    # home/jonathan.nix and called from both wrappers so the shadowing
    # copy here cannot drift from the one it shadows.
    # One line on purpose. The resolution, the no-op probe, the degrade
    # paths and the systemd-run invocation all live in
    # home/claude-egress-launch.nix, because the VSCodium extension
    # spawns a process and cannot see a shell function — and two copies
    # of this logic would drift silently toward "looks observed, isn't".
    #
    # Still not `exec`: that would replace this interactive login shell,
    # so quitting Claude Code would close the terminal (the PR #184
    # failure class). The script execs internally, in its own process,
    # which is free.
    #
    # XDG_RUNTIME_DIR no longer needs zsh's `local -x` dance either: the
    # default is applied inside the child, so it cannot leak into the
    # calling terminal by construction rather than by care.
    _claude_slice() { "${claudeEgressLaunch}/bin/claude-egress-launch" "$@" }

    # Every branch goes through _claude_slice, so the slice confinement
    # is unconditional — the --continue decision only picks the argv.
    claude() {
      clear
      if _claude_selects_session "$@"; then
        _claude_slice "$@"
      else
        _claude_slice --continue "$@"
      fi
    }
    claudee() { clear; _claude_slice "$@"; }
  '';
}
