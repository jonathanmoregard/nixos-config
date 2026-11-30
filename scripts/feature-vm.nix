# Builds the `feature-vm` control tool (scripts/feature-vm.sh).
#
# `memoryRunner` is nix-memory-run from modules/nixos/build-coordination.nix;
# the check in flake.nix passes a pass-through fake instead.
{ pkgs, memoryRunner, name ? "feature-vm", display ? null }:
let
  screencap = pkgs.writeShellApplication {
    name = "feature-vm-screencap";
    runtimeInputs = with pkgs; [ socat netpbm ];
    text = builtins.readFile ./feature-vm-screencap.sh;
  };

  # QEMU runs this on the host for each guest connection to
  # 10.0.2.100:443 (the guestfwd in feature-vm.sh), with the connection on
  # stdin/stdout. The destination is fixed here, so the guest cannot pick
  # another one.
  anthropicFwd = pkgs.writeShellApplication {
    name = "feature-vm-anthropic-fwd";
    runtimeInputs = [ pkgs.socat ];
    text = "exec socat STDIO TCP:api.anthropic.com:443";
  };

  tool = pkgs.writeShellApplication {
    inherit name;
    # `nix`, `ssh`/`scp` and `systemd-run`/`systemctl` deliberately come from the host
    # PATH: the host's `nix` is the memory-coordinating wrapper, and the
    # user systemd instance must match the host's systemd.
    runtimeInputs = with pkgs; [ coreutils git ];
    text = import ../lib/script.nix ./feature-vm-58.sh {
      memoryRunner = memoryRunner;
      screencap = screencap;
      anthropicFwd = anthropicFwd;
      feature_vm_target_nix = ./feature-vm-target.nix;
      v52 = pkgs.lib.optionalString (display != null) ''
        export FEATURE_VM_DISPLAY=${pkgs.lib.escapeShellArg display}
      '';
      readFile = builtins.readFile ./feature-vm.sh;
    };
  };
in
tool // { inherit screencap; }
