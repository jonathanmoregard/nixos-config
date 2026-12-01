{ pkgs, relay ? null }:

# github-app-mcp-server — the GitHub MCP server, authenticated as the GitHub
# App, for jonathan's MCP clients. It never touches the App key: it resolves
# the installation from ~/.config/github-app/config
# (home/github-app-installations.nix) and relays stdio to the App key
# broker's MCP socket (modules/nixos/github-app-broker), where
# github-mcp-server runs as the key's owner and refreshes its own tokens.
#
# Contract: `github-app-mcp-server [--owner <login>] <server args...>`. An
# optional leading `--owner <login>` selects that owner's App installation
# and is consumed here; there is no fallback to the personal installation.
# The remaining args reach the server unchanged and each must be one word;
# the broker admits only tool-policy flags. MCP toolsets and tool exclusions
# are policy and live only in ai-client-config, never here.
let
  sockets = import ../modules/nixos/github-app-broker/sockets.nix;
  installations = import ./github-app-installations.nix { inherit pkgs; };

  # github-app-mcp-relay <header>: send the header line, then splice stdio
  # to the broker's MCP socket until either side closes.
  defaultRelay = pkgs.writeShellApplication {
    name = "github-app-mcp-relay";
    runtimeInputs = [ pkgs.coreutils pkgs.socat ];
    text = ''
      exec socat STDIO UNIX-CONNECT:${sockets.mcp} < <(printf '%s\n' "$1"; exec cat)
    '';
  };
  relayBin = if relay == null then defaultRelay else relay;
in
pkgs.writeShellApplication {
  name = "github-app-mcp-server";
  text = import ../lib/script.nix ./github-app-mcp-server.sh {
    installations = installations;
    relayBin = relayBin;
  };
}
