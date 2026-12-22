{ pkgs, ... }:
# Daily sweep of merged or inactive worktrees and merged local branches. The
# fail-closed rules live in home/worktree-sweep-script.nix and are tested by
# tests/worktree-sweep.nix. Home-manager rather than NixOS because the
# worktrees and gh's App host token are jonathan's.
let
  # No arguments: tests/worktree-sweep.nix asserts this ExecStart is
  # byte-identical to the script built with its defaults, so passing roots here
  # would build a second derivation.
  sweepScript = import ./worktree-sweep-script.nix { inherit pkgs; };
in
{
  systemd.user.services.worktree-sweep = {
    Unit.Description = "Sweep merged-or-inactive worktrees and merged branches";
    Service = {
      Type = "oneshot";
      ExecStart = "${sweepScript}/bin/worktree-sweep";
      Nice = 10;
      # Light hardening only: the job deletes worktrees under the home
      # directory and gh needs the host token and network, so ProtectHome or
      # ProtectSystem=strict would break it.
      NoNewPrivileges = "yes";
      PrivateTmp = "yes";
    };
  };

  systemd.user.timers.worktree-sweep = {
    Unit.Description = "Daily merged-or-inactive worktree sweep";
    Timer = {
      OnCalendar = "daily";
      # Laptop: catch up after suspend/boot when midnight was missed.
      Persistent = true;
      RandomizedDelaySec = "30min";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
