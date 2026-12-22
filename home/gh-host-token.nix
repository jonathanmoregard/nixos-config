# gh wrapper (gh.sh) and git credential helper (gh-app-credential.sh) that act
# as the GitHub App, with the token gh-token.service (home/claude-services.nix)
# mints for the owner of the repo at hand. The wrapper shadows the system gh
# because home.packages precedes /run/current-system/sw/bin on PATH.
#
# Both fail closed. Only an absent org token falls back to the personal one;
# nothing falls back to gh's keyring, which holds the founder's admin PAT. The
# unwrapped /run/current-system/sw/bin/gh still acts as the founder.
{ pkgs }:
let
  maxAgeMinutes = 55;

  # normalize_owner: lowercased owner, rc 1 unless a plausible login (keeps
  #   `..`, slashes and empties out of the token path).
  # owner_from_repo_spec: owner of OWNER/NAME, HOST/OWNER/NAME or a remote
  #   URL; rc 1 for another host or anything without OWNER/NAME.
  # load_token <file>: sets host_token, or host_token_error and returns 1.
  tokenLib = ''
    token_root="''${HOME:-}/.cache/gh-tokens/host"

    normalize_owner() {
      local owner="''${1,,}"
      [[ "$owner" =~ ^[a-z0-9][a-z0-9-]*$ ]] || return 1
      printf '%s\n' "$owner"
    }

    owner_from_repo_spec() {
      local spec="''${1%/}" rest host path
      spec="''${spec%.git}"
      case "$spec" in
        *://*)
          rest="''${spec#*://}"
          host="''${rest%%/*}"
          host="''${host##*@}"
          host="''${host%%:*}"
          [ "$rest" != "''${rest#*/}" ] || return 1
          path="''${rest#*/}"
          ;;
        *@*:*)
          rest="''${spec#*@}"
          host="''${rest%%:*}"
          path="''${rest#*:}"
          ;;
        */*/*)
          host="''${spec%%/*}"
          path="''${spec#*/}"
          ;;
        */*)
          host=github.com
          path="$spec"
          ;;
        *) return 1 ;;
      esac
      [ "''${host,,}" = github.com ] || return 1
      case "$path" in
        ?*/?*) ;;
        *) return 1 ;;
      esac
      case "''${path#*/}" in
        */*) return 1 ;;
      esac
      normalize_owner "''${path%%/*}"
    }

    token_file_for_owner() {
      if [ -n "''${1:-}" ] && [ -e "$token_root/$1/token" ]; then
        printf '%s\n' "$token_root/$1/token"
      else
        printf '%s\n' "$token_root/token"
      fi
    }

    load_token() {
      local file="$1" mtime now age
      host_token=""
      host_token_error=""
      if [ -z "''${HOME:-}" ]; then
        host_token_error="HOME is unset, cannot locate the GitHub App host token; no fallback to a personal token. Fix: systemctl --user start gh-token.service"
        return 1
      fi
      if [ ! -s "$file" ]; then
        host_token_error="GitHub App host token $file is missing or empty; no fallback to a personal token. Fix: systemctl --user start gh-token.service"
        return 1
      fi
      # Callers run this under `if !`, which switches errexit off inside the
      # function, so every step checks its own result: a failed stat or date
      # must refuse, never slip through as an empty number.
      mtime=$(stat -c %Y -- "$file" 2>/dev/null) || mtime=""
      now=$(date +%s 2>/dev/null) || now=""
      if ! [[ "$mtime" =~ ^[0-9]+$ && "$now" =~ ^[0-9]+$ ]]; then
        host_token_error="cannot determine the age of GitHub App host token $file (stat or date failed); no fallback to a personal token. Fix: systemctl --user start gh-token.service"
        return 1
      fi
      if [ $(( now - mtime )) -lt -60 ]; then
        host_token_error="GitHub App host token $file is dated in the future ($(( (mtime - now) / 60 )) min ahead of the clock); no fallback to a personal token. Fix: systemctl --user start gh-token.service"
        return 1
      fi
      age=$(( (now - mtime) / 60 ))
      if [ "$age" -ge ${toString maxAgeMinutes} ]; then
        host_token_error="GitHub App host token $file is stale (''${age} min old, limit ${toString maxAgeMinutes}); no fallback to a personal token. Fix: systemctl --user start gh-token.service"
        return 1
      fi
      host_token=$(<"$file")
      if [ -z "$host_token" ]; then
        host_token_error="GitHub App host token $file is empty; no fallback to a personal token. Fix: systemctl --user start gh-token.service"
        return 1
      fi
    }
  '';

  gh = pkgs.writeShellApplication {
    name = "gh";
    runtimeInputs = [ pkgs.coreutils ];
    text = import ../lib/script.nix ./gh.sh {
      gh = pkgs.gh;
      tokenLib = tokenLib;
      git = pkgs.git;
    };
  };

  credentialHelper = pkgs.writeShellApplication {
    name = "gh-app-credential";
    runtimeInputs = [ pkgs.coreutils ];
    text = import ../lib/script.nix ./gh-app-credential.sh {
      tokenLib = tokenLib;
    };
  };
in
{
  inherit gh credentialHelper;
}
