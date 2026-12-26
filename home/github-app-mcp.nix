{ pkgs, relay ? null }:

# github-app-mcp-server [--owner <login>] <server args...>: the GitHub MCP
# server as the GitHub App. It never touches the App key: it resolves the
# installation from ~/.config/github-app/config and relays stdio to the App key
# broker's MCP socket. --owner has no fallback to the personal installation.
# The other args pass through, one word each; the broker admits only
# tool-policy flags. Toolsets and tool exclusions live in ai-client-config.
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
