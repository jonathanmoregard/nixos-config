# Test-only HM entrypoint for vm-claude-egress. Imports home/jonathan.nix,
# unlike its siblings: the lane checks that claude-egress-slice.nix's
# claude()/claudee() (initContent with mkAfter) win over jonathan.nix's
# definitions, and it needs jonathan.nix's ~/.local/bin PATH entry to plant a
# fake native-installer `claude`. The rest of jonathan-linux.nix stays out, so
# the drvPath ignores edits there.
{ ... }:
{
  imports = [
    ./jonathan.nix
    ./claude-egress-slice.nix
  ];
}
