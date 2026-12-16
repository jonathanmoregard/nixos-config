{ pkgs, ... }:
let
  # Shared with home/claude-codium-config.nix, which installs this same file
  # as the initial local.md. The probe below decides "has anything been
  # written here" by comparing against it, so a second copy of the text would
  # read as drift on every host the moment one copy was edited.
  codiumLocalSeed = ./claude-codium/local-seed.md;

  # Shared with home/vscodium.nix, which runs the same binary's `record`
  # subcommand from its activation entry. One leaf-diff for both halves: a
  # second copy would let this report call a key clean that the activation
  # merge discarded an hour earlier.
  vscodiumDriftTool = import ./vscodium-drift-tool.nix { inherit pkgs; };

  analyzerScript = pkgs.writeShellApplication {
    name = "nixos-drift-analyzer";
    runtimeInputs = with pkgs; [
      coreutils
      diffutils
      findutils
      gawk
      git
      gnugrep
      gnused
      nix
    ];
    text = import ../lib/script.nix ./nixos-drift-analyzer.sh {
      nix = pkgs.nix;
      vscodiumDriftTool = vscodiumDriftTool;
      codiumLocalSeed = codiumLocalSeed;
    };
  };

  unitFailure = import ../lib/unit-failure.nix { inherit pkgs; };
in
{
  home.packages = [ analyzerScript ];

  systemd.user.services = {
    nixos-drift-analyzer = {
      Unit.Description = "Detect undeclared NixOS state drift";
      Service = {
        Type = "oneshot";
        ExecStart = "${analyzerScript}/bin/nixos-drift-analyzer";
        TimeoutStartSec = 120;
        ExecStopPost = [ (unitFailure.user { summary = "NixOS drift analyzer failed; the last good report was kept."; }) ];
      };
    };
  };

  systemd.user.timers.nixos-drift-analyzer = {
    Unit.Description = "NixOS drift analyzer — hourly";
    Timer = {
      OnCalendar = "hourly";
      AccuracySec = "5min";
      RandomizedDelaySec = "5min";
      Persistent = true;
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
