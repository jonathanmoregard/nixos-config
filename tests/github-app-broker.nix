# github-app-broker — request-handling harness for the two programs behind
# the GitHub App key broker's sockets (modules/nixos/github-app-broker/
# programs.nix). Each connection's bytes arrive on stdin exactly as systemd
# hands them over (Accept=yes), so the harness pipes requests in directly.
# A fake GitHub API on loopback (tests/lib/fake-github-api.py) verifies
# every JWT against the fixture key and knows three installations: 456
# (jonathanmoregard), 789 (klaffat) and 999 (stranger, not allowed).
#
# Covers the strict request grammar (anything else refused before GitHub is
# asked), the configured App id, the owner restriction, the permission cap
# sent with every token request, forced MCP lockdown and the MCP flag
# allowlist, against a fake
# github-mcp-server that records its argv and stdin. Socket permissions, the
# key's file mode and the real MCP server are vm-base's.
# Boots nothing; runs in seconds.
#
# Run: nix build .#checks.x86_64-linux.github-app-broker -L
{ pkgs }:

let
  fixture = import ./lib/github-app-key-fixture.nix { inherit pkgs; };
  port = 8788;

  fakeServer = pkgs.writeShellApplication {
    name = "github-mcp-server";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      printf '%s\n' "$@" > "$CAPTURE_DIR/argv"
      cat > "$CAPTURE_DIR/stdin"
    '';
  };

  programs = import ../modules/nixos/github-app-broker/programs.nix {
    inherit pkgs;
    apiUrl = "http://127.0.0.1:${toString port}";
    appId = 1;
    allowedOwners = [ "JonathanMoregard" "klaffat" ];
    tokenPermissions = { contents = "write"; metadata = "read"; };
    githubMcpServer = fakeServer;
  };
in
pkgs.runCommand "github-app-broker-harness"
  {
    nativeBuildInputs = with pkgs; [ bash coreutils curl gnugrep python3 ];
  } (import ../lib/script.nix ./github-app-broker-harness.sh {
    fixture = fixture;
    fake_github_api_py = ./lib/fake-github-api.py;
    port = toString port;
    openssl = pkgs.openssl;
    mintToken = programs.mintToken;
    jq = pkgs.jq;
    mcpSession = programs.mcpSession;
  })
