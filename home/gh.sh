# An explicit token is the caller's deliberate choice (e.g. a unit that
# loads its own credential); gh itself prefers GH_TOKEN over GITHUB_TOKEN.
if [ -n "${GH_TOKEN:-}" ] || [ -n "${GITHUB_TOKEN:-}" ]; then
  exec @gh@/bin/gh "$@"
fi
@tokenLib@

# Which repo will gh act on? The first source that is PRESENT decides,
# even when it names no org with a token (then: personal): an explicit
# -R elsewhere makes the cwd's origin irrelevant.
spec=""
have_spec=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    --) break ;;
    -R | --repo) spec="${args[i + 1]:-}"; have_spec=1; i=$((i + 1)) ;;
    --repo=*) spec="${args[i]#--repo=}"; have_spec=1 ;;
    -R?*) spec="${args[i]#-R}"; have_spec=1 ;;
  esac
done
# `gh repo view|clone|... OWNER/NAME`: the first positional that parses.
if [ -z "$have_spec" ] && [ "${1:-}" = repo ]; then
  for arg in "${@:3}"; do
    [ "$arg" = -- ] && break
    case "$arg" in -*) continue ;; esac
    if owner_from_repo_spec "$arg" >/dev/null; then
      spec="$arg"
      have_spec=1
      break
    fi
  done
fi
# Owner-only sources, after -R and before GH_REPO.
owner=""
have_owner=""
# `gh api [/]repos/OWNER/...` or `[/]orgs/OWNER...`: the first argument
# of that shape (flag values such as `-X GET` or `-f k=v` never match).
# A placeholder like repos/{owner}/{repo} is no owner: gh fills it from
# GH_REPO or the cwd repo, so the selection falls through to those too.
if [ -z "$have_spec" ] && [ "${1:-}" = api ]; then
  for arg in "${@:2}"; do
    [ "$arg" = -- ] && break
    arg="${arg#/}"
    arg="${arg%%\?*}"
    case "$arg" in
      repos/?* | orgs/?*)
        rest="${arg#*/}"
        if owner=$(normalize_owner "${rest%%/*}"); then
          have_owner=1
          break
        fi
        owner=""
        ;;
    esac
  done
fi
# `gh repo list OWNER`: the first positional, skipping flag values.
if [ -z "$have_spec" ] && [ "${1:-}" = repo ] && [ "${2:-}" = list ]; then
  skip=""
  for arg in "${@:3}"; do
    if [ -n "$skip" ]; then
      skip=""
      continue
    fi
    case "$arg" in
      --) break ;;
      -L | --limit | -l | --language | --topic | --visibility | --json | -q | --jq | -t | --template)
        skip=1
        continue
        ;;
      -*) continue ;;
    esac
    have_owner=1
    owner=$(normalize_owner "$arg") || owner=""
    break
  done
fi
if [ -z "$have_spec" ] && [ -z "$have_owner" ] && [ -n "${GH_REPO:-}" ]; then
  spec="$GH_REPO"
  have_spec=1
fi
if [ -z "$have_spec" ] && [ -z "$have_owner" ]; then
  spec=$(@git@/bin/git config --get remote.origin.url 2>/dev/null) || spec=""
fi
if [ -z "$have_owner" ]; then
  owner=$(owner_from_repo_spec "$spec") || owner=""
fi

token_file=$(token_file_for_owner "$owner")
if ! load_token "$token_file"; then
  echo "gh: $host_token_error" >&2
  exit 1
fi
export GH_TOKEN="$host_token"
exec @gh@/bin/gh "$@"
