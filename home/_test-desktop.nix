# Test-only HM entrypoint for vm-desktop.
{ ... }:
{
  imports = [
    ./_test-base.nix
    ./jonathan.nix
    ./cinnamon.nix
    ./cinnamon-watchdog.nix
    ./lid-guard.nix
    ./notification-log.nix
    ./desktop-apps.nix
  ];
}
