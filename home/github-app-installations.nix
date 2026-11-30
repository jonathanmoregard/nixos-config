{ pkgs }:

# github-app-installations <config> — the GitHub App installations jonathan's
# config names, one per line: `<app_id> <installation_id>` for the personal
# installation first, then `<app_id> <installation_id> <owner>` for each
# ORG_INSTALLATIONS entry (owner lowercased). The single reader of
# ~/.config/github-app/config for the App key broker's clients
# (home/github-app-mint.nix, home/github-app-mcp.nix).
#
# The file is shell-assignment syntax but is read strictly as data: values are
# never evaluated, a value needing expansion is refused without being echoed,
# and keys other than APP_ID, INSTALLATION_ID and ORG_INSTALLATIONS (KEY_PATH,
# TOKEN_ROOT, ...) are inert. Any invalid entry fails the whole listing, so a
# client never acts on a half-read config.
pkgs.writeShellApplication {
  name = "github-app-installations";
  text = builtins.readFile ./github-app-installations.sh;
}
