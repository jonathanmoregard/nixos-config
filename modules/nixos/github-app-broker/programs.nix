# The two programs behind the GitHub App key broker's sockets (./default.nix).
# systemd runs one per accepted connection, as github-app, with the
# connection on stdin/stdout and the key path as $1. tests/github-app-broker.nix
# drives them directly.
#
# The request line is the caller's data: it is matched whole against a fixed
# grammar (single spaces, numeric ids, a length cap) before anything is done
# with it, never evaluated, and never echoed back except as the flag name a
# refusal names. Only `appId` is signed for, and before the key signs for an
# installation, GitHub is asked whose it is; only `allowedOwners` are served.
{ pkgs, apiUrl, appId, allowedOwners, tokenPermissions
, githubMcpServer ? pkgs.github-mcp-server }:
let
  lib = pkgs.lib;
  owners = lib.concatMapStringsSep " " lib.toLower allowedOwners;
  # The ceiling for every token. GitHub refuses (422) a request naming a
  # permission the installation lacks, so each request carries this cap
  # intersected with what the installation holds: widening the App on GitHub
  # does not widen tokens, and narrowing it does not break minting.
  permissionsJson = builtins.toJSON tokenPermissions;

  # Shared by both programs. `refuse` is defined by each, since only the
  # token socket may answer on stdout.
  common = ''
    export LC_ALL=C
    key="$1"
    api_url=${lib.escapeShellArg apiUrl}
    allowed_owners=${lib.escapeShellArg owners}
    app_id_configured=${toString appId}

    # read_request <max-bytes>: one newline-terminated line into $line. A
    # line that hits the cap, a missing newline and a silent caller are all
    # refusals; bash reads a socket byte by byte, so nothing after the
    # newline (the MCP stream) is consumed.
    read_request() {
      line=""
      IFS= read -r -t 10 -n "$1" line || refuse "no complete request line"
      [ "''${#line}" -lt "$1" ] || refuse "request line too long"
    }

    b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

    # sign_jwt <app_id>: the App JWT, valid 9 minutes, into $jwt. It reaches
    # curl through a file descriptor, never argv.
    sign_jwt() {
      local now header payload signature
      now=$(date +%s)
      header=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
      payload=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' "$((now - 60))" "$((now + 540))" "$1" | b64url)
      signature=$(printf '%s.%s' "$header" "$payload" | openssl dgst -sha256 -sign "$key" | b64url) \
        || refuse "could not sign the App JWT"
      [ -n "$signature" ] || refuse "could not sign the App JWT"
      jwt="$header.$payload.$signature"
    }

    # github <method> <path> [curl args...]: one App-authenticated call.
    github() {
      local method="$1" path="$2"
      shift 2
      curl -sS --fail-with-body --max-time 30 -X "$method" \
        -H @<(printf 'Authorization: Bearer %s\n' "$jwt") \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        "$@" "$api_url$path" 2>&1
    }

    # require_allowed_owner <installation_id>: refuse unless the installation
    # belongs to one of allowed_owners. Leaves GitHub's answer in
    # $installation for the permission intersection.
    require_allowed_owner() {
      local login
      installation=$(github GET "/app/installations/$1") \
        || refuse "GitHub does not know installation $1 of this App"
      login=$(jq -r '.account.login // empty | ascii_downcase' <<< "$installation" 2>/dev/null) || login=""
      [[ "$login" =~ ^[a-z0-9][a-z0-9-]{0,38}$ ]] \
        || refuse "GitHub named no account for installation $1"
      case " $allowed_owners " in
        *" $login "*) ;;
        *) refuse "installation $1 belongs to '$login', which is not an allowed owner" ;;
      esac
    }

    # require_app_id <app_id>: the client names the App, the broker decides.
    require_app_id() {
      [ "$1" = "$app_id_configured" ] || refuse "app id $1 is not the configured App"
    }

    id='[0-9]{1,20}'
  '';
in
{
  # One line in: `<app_id> <installation_id> [<repo_id>]`. One line out:
  # GitHub's installation-token JSON, or `refused: <reason>` /
  # `error: <GitHub's answer>`.
  mintToken = pkgs.writeShellApplication {
    name = "github-app-mint-token";
    runtimeInputs = with pkgs; [ coreutils curl jq openssl ];
    text = import ../../../lib/script.nix ./github-app-mint-token.sh {
      common = common;
      permissionsJson = lib.escapeShellArg permissionsJson;
    };
  };

  # One header line in: `<app_id> <installation_id> [<flag> [<value>]]...`,
  # then the MCP stdio stream in both directions, served by
  # github-mcp-server in App mode (it refreshes its own installation tokens
  # for the session). Refusals go to the journal only: stdout is the MCP
  # stream.
  mcpSession = pkgs.writeShellApplication {
    name = "github-app-mcp-session";
    runtimeInputs = with pkgs; [ coreutils curl jq openssl ];
    text = import ../../../lib/script.nix ./github-app-mcp-session.sh {
      common = common;
      githubMcpServer = githubMcpServer;
    };
  };
}
