set -euo pipefail
echo "gh $*" >> "$FAKE_LOG"
[ "$1" = api ] || { echo "fake gh: only 'gh api' is faked" >&2; exit 2; }
shift
paginate=false jq_expr=
while [ "$#" -gt 1 ]; do
  case "$1" in
    --paginate) paginate=true; shift ;;
    --jq) jq_expr=$2; shift 2 ;;
    *) echo "fake gh: unexpected option $1" >&2; exit 2 ;;
  esac
done
endpoint=$1
if [ -e "$FAKE_DIR/offline" ]; then
  echo "error connecting to api.github.com" >&2; exit 1
fi
path=${endpoint%%\?*}
query=""; [[ "$endpoint" != *\?* ]] || query=${endpoint#*\?}
if [ "$path" = installation/repositories ]; then
  owner=
  for candidate in "$FAKE_DIR"/*; do
    [ -d "$candidate" ] || continue
    candidate_owner=${candidate##*/}
    if [ "${GH_TOKEN:-}" = "ghs_fixture_$(cksum <<< "$candidate_owner" | cut -d' ' -f1)" ]; then
      owner=$candidate_owner
      break
    fi
  done
  if [ -z "$owner" ]; then
    echo '{"message":"Bad credentials","status":"401"}'
    echo "gh: Bad credentials (HTTP 401)" >&2; exit 1
  fi
  dir="$FAKE_DIR/$owner"
  key=installation_repositories
else
  IFS=/ read -r _ owner name rest <<< "$path"
  if [ "${GH_TOKEN:-}" != "ghs_fixture_$(cksum <<< "$owner" | cut -d' ' -f1)" ]; then
    echo '{"message":"Bad credentials","status":"401"}'
    echo "gh: Bad credentials (HTTP 401)" >&2; exit 1
  fi
  dir="$FAKE_DIR/$owner/$name"
  key=$(tr / _ <<< "${rest:-repo}")
fi
if [ -f "$dir/$key.http" ]; then   # "<code> <message>"
  read -r code msg < "$dir/$key.http"
  jq -cn --arg m "$msg" --arg c "$code" '{message: $m, status: $c}'
  echo "gh: $msg (HTTP $code)" >&2; exit 1
fi
emit() { if [ -n "$jq_expr" ]; then jq -c "$jq_expr"; else cat; fi; }
if [ -f "$dir/$key.raw" ]; then
  emit < "$dir/$key.raw"
  exit 0
fi
if [ "$key" = installation_repositories ]; then
  emit < "$dir/repositories.json"
  exit 0
fi
param() { tr '&' '\n' <<< "$query" | sed -n "s/^$1=//p"; }
case "$key" in
  repo) jq -cn --arg f "$owner/$name" '{full_name: $f, default_branch: "main"}' ;;
  dependabot_alerts) cat "$dir/alerts.json" 2>/dev/null || echo '[]' ;;
  pulls) cat "$dir/pulls.json" 2>/dev/null || echo '[]' ;;
  actions_workflows)
    per=$(param per_page); [ -n "$per" ] || per=30
    if $paginate; then
      { cat "$dir/workflows.json" 2>/dev/null || echo '{"total_count":0,"workflows":[]}'; } | jq -c \
        --argjson per "$per" '.workflows as $all
          | ([range(0; ($all | length); $per)] | if length == 0 then [0] else . end)[] as $i
          | {total_count: ($all | length), workflows: $all[$i:$i + $per]}' | emit
    else
      { cat "$dir/workflows.json" 2>/dev/null || echo '{"total_count":0,"workflows":[]}'; } | jq -c \
        --argjson per "$per" '.workflows as $all
          | {total_count: ($all | length), workflows: $all[0:$per]}' | emit
    fi ;;
  # Repo-wide or one workflow's runs, newest first, paged by per_page
  # (GitHub's default 30). --paginate follows every page.
  actions_runs|actions_workflows_*_runs)
    wf=""; [ "$key" = actions_runs ] || { wf=${key#actions_workflows_}; wf=${wf%_runs}; }
    per=$(param per_page); [ -n "$per" ] || per=30
    { cat "$dir/runs.json" 2>/dev/null || echo '[]'; } | jq -c \
      --arg wf "$wf" --arg per "$(param per_page)" \
      --arg event "$(param event)" --arg branch "$(param branch)" --arg sha "$(param head_sha)" \
      --arg status "$(param status)" '
      map(select(($wf == "" or (.workflow_id | tostring) == $wf)
                 and ($event == "" or .event == $event) and ($branch == "" or .head_branch == $branch)
                 and ($sha == "" or .head_sha == $sha) and ($status == "" or .status == $status)))
      | sort_by(.created_at) | reverse' |
      if $paginate; then
        jq -c --argjson per "$per" '. as $all
          | ([range(0; length; $per)] | if length == 0 then [0] else . end)[] as $i
          | {total_count: ($all | length), workflow_runs: $all[$i:$i + $per]}' | emit
      else
        jq -c --argjson per "$per" '{total_count: length, workflow_runs: .[0:$per]}' | emit
      fi ;;
  *) echo '{"message":"Not Found","status":"404"}'; echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
esac
