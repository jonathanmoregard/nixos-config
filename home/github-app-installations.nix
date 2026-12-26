{ pkgs }:

# github-app-installations <config>: one line per GitHub App installation,
# `<app_id> <installation_id>` for the personal one first, then `<app_id>
# <installation_id> <owner>` per ORG_INSTALLATIONS entry (lowercased).
#
# The config is read as data, never evaluated: a value needing expansion is
# refused without being echoed, other keys are ignored, and any invalid entry
# fails the whole listing so no client acts on a half-read config.
pkgs.writeShellApplication {
  name = "github-app-installations";
  text = builtins.readFile ./github-app-installations.sh;
}
