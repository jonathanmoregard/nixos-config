# Test-only HM entrypoint for vm-claude-pane: the SessionStart hook and enricher
# from home/kitty.nix, tested on a fake `kitty @ ls` payload without X. Nothing
# else is imported, so the drvPath ignores edits elsewhere.
{ ... }:
{
  imports = [
    ./_test-base.nix
    ./kitty.nix
  ];
}
