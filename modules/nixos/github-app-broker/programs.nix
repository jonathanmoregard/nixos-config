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
    # Splits the result instead of handing back curl's mixed output:
    #   gh_rc      curl's exit (non-zero: no complete HTTP answer — 6 DNS,
    #              7 connect, 18 cut off mid-body, 28 timeout, 52 empty)
    #   gh_status  the HTTP status (000 when there was none)
    #   gh_err     curl's own one-line error message (%{errormsg})
    #   gh_body    the response body — trusted only on gh_rc 0 + 2xx
    # No --fail: an HTTP error is told apart by gh_status, not by exit 22.
    github() {
      local method="$1" path="$2" out
      shift 2
      gh_rc=0
      out=$(curl -s --max-time 30 -X "$method" \
        -H @<(printf 'Authorization: Bearer %s\n' "$jwt") \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        -w '\n%{http_code} %{errormsg}' \
        "$@" "$api_url$path") || gh_rc=$?
      local meta="''${out##*$'\n'}"
      gh_body="''${out%$'\n'*}"
      [ "$gh_body" != "$out" ] || gh_body=""
      gh_status="''${meta%% *}"
      gh_err="''${meta#* }"
      # No trailer (curl killed before -w printed): the last line is body,
      # possibly a token fragment, so none of the output is kept.
      if ! [[ "$gh_status" =~ ^[0-9]{3}$ ]]; then
        gh_status=000
        gh_err="curl ended without reporting a status"
        gh_body=""
      fi
    }

    # one_line <text>: fit for one protocol line and the journal — newlines
    # folded, control bytes stripped, bounded.
    one_line() { tr '\n\r' '  ' <<< "$1" | tr -d '[:cntrl:]' | cut -c1-300; }

    # github_failure <what>: after `github`, rc 0 and nothing printed when
    # GitHub answered 2xx in full; else rc 1 and one line saying which
    # failure it was. Built from the status, curl's own message and the
    # `message` field of GitHub's JSON error ONLY — never the raw body,
    # which on a 201 cut off mid-transfer still carries the token. Telling
    # "unreachable" from "refused" is the point: the 2026-11-28 resume-time
    # failures (no Wi-Fi yet) were reported as "GitHub does not know
    # installation N" and sent the investigation the wrong way.
    github_failure() {
      local message
      if [ "$gh_rc" != 0 ]; then
        printf 'cannot reach GitHub to %s (curl exit %s): %s\n' "$1" "$gh_rc" "$(one_line "$gh_err")"
        return 1
      fi
      if ! [[ "$gh_status" =~ ^2 ]]; then
        message=$(jq -r '.message // empty | strings' <<< "$gh_body" 2>/dev/null) || message=""
        printf 'GitHub refused to %s: HTTP %s %s\n' "$1" "$gh_status" "$(one_line "$message")"
        return 1
      fi
    }

    # require_allowed_owner <installation_id>: refuse unless the installation
    # belongs to one of allowed_owners. Leaves GitHub's answer in
    # $installation for the permission intersection.
    require_allowed_owner() {
      local login failure
      github GET "/app/installations/$1"
      failure=$(github_failure "look up installation $1") || refuse "$failure"
      installation="$gh_body"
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
    text = ''
      refuse() {
        printf 'refused: %s\n' "$1"
        echo "github-app-mint-token: refused: $1" >&2
        exit 1
      }
      ${common}

      read_request 128
      [[ "$line" =~ ^($id)\ ($id)(\ ($id))?$ ]] \
        || refuse "request must be: <app_id> <installation_id> [<repo_id>]"
      app_id="''${BASH_REMATCH[1]}"
      installation_id="''${BASH_REMATCH[2]}"
      repo_id="''${BASH_REMATCH[4]}"

      require_app_id "$app_id"
      sign_jwt "$app_id"
      require_allowed_owner "$installation_id"
      # Each capped permission the installation holds, at the lower of the
      # two levels; one it does not hold is left out.
      permissions=$(jq -c --argjson cap ${lib.escapeShellArg permissionsJson} '
        (.permissions // {}) as $held
        | $cap | with_entries(
            select($held[.key] != null)
            | .value = (if .value == "write" and ($held[.key] == "write" or $held[.key] == "admin")
                        then "write" else "read" end))
      ' <<< "$installation" 2>/dev/null) || refuse "GitHub named no permissions for installation $installation_id"
      [ "$permissions" != '{}' ] || refuse "installation $installation_id holds none of the permitted permissions"
      body="{\"permissions\":$permissions}"
      [ -z "$repo_id" ] || body="{\"permissions\":$permissions,\"repository_ids\":[$repo_id]}"
      github POST "/app/installations/$installation_id/access_tokens" -d "$body"
      if ! what=$(github_failure "mint for installation $installation_id"); then
        echo "github-app-mint-token: $what" >&2
        printf 'error: %s\n' "$what"
        exit 1
      fi
      # A 2xx whose body is not a token (truncated without a length, or
      # garbage) is an error too — and its body, which may hold a token
      # fragment, is not repeated.
      if ! jq -e '.token | strings | length > 0' <<< "$gh_body" >/dev/null 2>&1; then
        what="GitHub answered HTTP $gh_status for installation $installation_id without a readable token"
        echo "github-app-mint-token: $what" >&2
        printf 'error: %s\n' "$what"
        exit 1
      fi
      response=$(jq -c . <<< "$gh_body")
      echo "github-app-mint-token: minted for installation $installation_id''${repo_id:+ repo $repo_id}" >&2
      printf '%s\n' "$response"
    '';
  };

  # One header line in: `<app_id> <installation_id> [<flag> [<value>]]...`,
  # then the MCP stdio stream in both directions, served by
  # github-mcp-server in App mode (it refreshes its own installation tokens
  # for the session). Refusals go to the journal only: stdout is the MCP
  # stream.
  mcpSession = pkgs.writeShellApplication {
    name = "github-app-mcp-session";
    runtimeInputs = with pkgs; [ coreutils curl jq openssl ];
    text = ''
      refuse() {
        echo "github-app-mcp-session: refused: $1" >&2
        exit 1
      }
      ${common}

      read_request 4096
      [[ "$line" =~ ^($id)\ ($id)((\ [[:graph:]]+)*)$ ]] \
        || refuse "header must be: <app_id> <installation_id> [args...]"
      app_id="''${BASH_REMATCH[1]}"
      installation_id="''${BASH_REMATCH[2]}"
      args=()
      IFS=' ' read -r -a args <<< "''${BASH_REMATCH[3]}"

      # The allowlist: which tools the session offers, and nothing else. A
      # flag that could point the key-holding server at another host, write
      # files or log traffic is refused by not being here.
      i=0
      while [ "$i" -lt "''${#args[@]}" ]; do
        flag="''${args[$i]}"
        case "$flag" in
          --toolsets | --tools | --exclude-tools)
            i=$((i + 1))
            [[ "''${args[$i]:-}" =~ ^[a-z0-9][a-z0-9_,-]*$ ]] \
              || refuse "value for $flag is not allowed"
            ;;
          --read-only | --lockdown-mode) ;;
          *)
            # Name a flag-shaped argument; never echo anything else.
            [[ "$flag" =~ ^--?[a-z][a-z-]{0,40}$ ]] && refuse "argument $flag is not allowed"
            refuse "argument is not allowed"
            ;;
        esac
        i=$((i + 1))
      done

      # Lockdown is not the client's to drop: content from users without
      # push access (the usual prompt-injection carrier) stays hidden.
      lockdown=(--lockdown-mode)
      for flag in "''${args[@]}"; do
        [ "$flag" != --lockdown-mode ] || lockdown=()
      done

      require_app_id "$app_id"
      sign_jwt "$app_id"
      require_allowed_owner "$installation_id"
      exec ${githubMcpServer}/bin/github-mcp-server stdio \
        --app-id "$app_id" \
        --app-installation-id "$installation_id" \
        --app-private-key-path "$key" \
        "''${args[@]}" "''${lockdown[@]}"
    '';
  };
}
