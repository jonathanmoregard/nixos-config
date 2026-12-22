# claude-egress-launch: the one way Claude Code is launched into
# claude-egress.slice, shared by the zsh `_claude_slice`
# (home/claude-egress-slice.nix) and VSCodium's claudeCode.claudeProcessWrapper
# (home/vscodium.nix), which the extension spawns instead of the claude binary.
# A shell function is not inherited by an editor-spawned process, and two copies
# of the launch would drift.
#
# `claude` is resolved from PATH at run time: the native installer under
# ~/.local/bin self-updates. Observation degrades but the tool always starts,
# saying so on stderr. The no-op probe runs first, because once systemd-run owns
# the session there is no fallback. systemd-run is pinned in runtimeInputs, so
# the degrade that fires is a missing user bus (GUI-spawned processes). `exec`
# is safe: this is a child process, not the login shell.
{ pkgs }:
pkgs.writeShellApplication {
  name = "claude-egress-launch";
  runtimeInputs = [
    pkgs.coreutils
    pkgs.systemd
  ];
  text = builtins.readFile ./claude-egress-launch.sh;
}
