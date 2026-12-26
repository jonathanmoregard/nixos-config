{ pkgs, ... }:
# Daily sweep of stale Cargo target dirs inside worktrees that worktree-sweep
# keeps. Predicates: home/cargo-target-sweep-script.nix; harness:
# tests/cargo-target-sweep.nix. A user unit, so /proc liveness and the Cargo
# flock refer to the session whose builds a bad delete would harm.
let
  # No arguments: roots and ages are the script's defaults, so the test can
  # compare this ExecStart byte for byte against its own import.
  sweepScript = import ./cargo-target-sweep-script.nix { inherit pkgs; };
in
{
  systemd.user.services.cargo-target-sweep = {
    Unit.Description = "Reclaim stale Cargo target directories";
    Service = {
      Type = "oneshot";
      ExecStart = "${sweepScript}/bin/cargo-target-sweep";
      # Compiling lanes are the point of this machine; reclaiming disk is not
      # worth stealing CPU or IO from them.
      Nice = 15;
      IOSchedulingClass = "idle";
      NoNewPrivileges = "yes";
      # No PrivateTmp: liveness comes from /proc, so it would gain nothing.
    };
  };

  systemd.user.timers.cargo-target-sweep = {
    Unit.Description = "Daily stale Cargo target directory sweep";
    Timer = {
      # 03:00 against worktree-sweep's 00:00, so the two do not walk the same
      # trees at once; tests/cargo-target-sweep.nix asserts the times differ.
      OnCalendar = "*-*-* 03:00:00";
      Persistent = true;
      RandomizedDelaySec = "45min";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
