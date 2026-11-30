prompt_file="$HOME/.claude/recursive-self-improvement/config/prompt.md"
# Proposals land in the state-dir sink, NOT in ~/.claude. ~/.claude
# is the live config repo the harness reads; a nightly writer inside
# it dirtied `git status` every morning until PR #202 removed the
# auto-committer that papered over it, and this line is what
# actually stops the dirtying. Spelled out in full rather than
# resolved through the compatibility symlink under ~/.claude: a
# writer that depends on a symlink existing is a writer that fails
# silently on a fresh machine, where it does not.
dest="$HOME/.local/state/claude-proposals/rsi"
config_file="$HOME/.claude/recursive-self-improvement/config/config.json"
# Component gate, and it runs FIRST — before the claude lookup, before
# the prompt read, before anything that could fail for an unrelated
# reason. RSI's parts are switched individually from config.json
# (components.daily_review / auto_research / permission_ledger), so
# pausing the nightly reviewer is a one-key JSON edit rather than a
# crontab PR — which is the whole reason the cron line below is live
# again after the 2026-08-02 usage-cap disable.
#
# Absent config, absent key or unparseable JSON all read as OFF here.
# This run is a headless Opus pass over the whole transcript corpus and
# its cost has never been measured; a config fault must not start it.
# The permission-ledger evaluator defaults the opposite way (absent =
# on) because it is cheap and it is the only stage that surfaces the
# permission ledger to a human. Expensive fails off, cheap fails on.
#
# The identity test lives INSIDE jq, and jq's exit status is the gate.
# It must not be a shell string comparison against a `jq -r` render:
# `-r` prints the JSON string "true" as the bare text `true`, exactly
# as it prints boolean true, so `[ "$enabled" = true ]` accepted a
# config typo of "daily_review": "true" and started the spend. Every
# other shape already failed shut, so the string was the whole hole.
# `jq -e` exits 1 when the expression yields false or null and 5 on
# malformed input; with `[ -r ]` in front, an unreadable or missing
# file never reaches jq. Boolean true is the only ON.
if ! [ -r "$config_file" ] \
  || ! jq -e '.components.daily_review == true' "$config_file" >/dev/null 2>&1; then
  echo "rsi-daily-review: components.daily_review is not boolean true in $config_file — skipping (no model call)"
  exit 0
fi
# claude is deliberately NOT in runtimeInputs (it lives in the user
# profile and updates independently); fail loudly if the cron PATH
# doesn't resolve it rather than dying cryptically mid-pipeline.
command -v claude >/dev/null 2>&1 || {
  echo "rsi-daily-review: claude not resolvable on PATH" >&2
  exit 127
}
if [ ! -r "$prompt_file" ]; then
  echo "rsi-daily-review: prompt file missing/unreadable: $prompt_file" >&2
  exit 1
fi
# Create the sink up front, before the hour-long model call rather
# than after it: on a fresh machine the state dir does not exist,
# and discovering that at the sink step would throw away the run.
# The python sink mkdir()s too — this is the cheap early failure.
# Deliberately no `-m 700`: with -p that mode reaches only the
# deepest component (shellcheck SC2174), the sink root above it
# already exists at the umask default, and `install -d` would chmod
# every existing ancestor up to ~/.local. The 0600 file mode the
# sink sets is the boundary that actually matters for content.
mkdir -p "$dest" || {
  echo "rsi-daily-review: cannot create proposal sink $dest" >&2
  exit 1
}
# Derive XDG_RUNTIME_DIR up front (cron doesn't set it): mktemp
# below and the bus check both depend on it — deriving it late
# would silently send mktemp to /tmp on every cron run.
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
# Raw model output derives from untrusted transcript content — keep
# it in the per-user tmpfs when available rather than world-listable
# /tmp (mktemp still gives 0600 either way).
tmpdir="/tmp"
[ -d "$XDG_RUNTIME_DIR" ] && tmpdir="$XDG_RUNTIME_DIR"
raw="$(mktemp -p "$tmpdir" rsi-daily-review.XXXXXX)"
prompt_tmp="$(mktemp -p "$tmpdir" rsi-daily-review-prompt.XXXXXX)"
trap 'rm -f "$raw" "$prompt_tmp"' EXIT
override="

## Headless run override (appended by the rsi-daily-review wrapper)

You are running non-interactively with READ-ONLY tools. Do not
attempt Write, Edit or Bash — they are not granted, and file
writes under ~/.claude are blocked in --print mode anyway.
Instead of writing proposal files in Step 4, emit each proposal
on stdout as:

===PROPOSAL: YYYY-MM-DD-<slug>.md===
<full proposal file body, frontmatter included>
===END PROPOSAL===

The delimiters must start at column one. Skip Step 5 (push)
entirely: a trusted wrapper persists these blocks to the
proposals directory, and pushing happens behind the proposals
intake gate."
# Window + inventory, selected deterministically (see rsiReviewInputs).
inputs_rc=0
inputs="$(rsi-review-inputs "$HOME/.claude/reflections/sessions" \
  "$(dirname "$dest")")" || inputs_rc=$?
if [ "$inputs_rc" -ne 0 ] && [ "$inputs_rc" -ne 3 ]; then
  echo "rsi-daily-review: rsi-review-inputs failed rc=$inputs_rc" >&2
  exit "$inputs_rc"
fi
# PR review feedback (see rsiPrFeedback) is an optional input: a gh
# outage, missing auth or a timeout costs this input, never the
# review. Auth: the GitHub App installation token minted by
# gh-token.service into ~/.cache/gh-tokens/host/token, read by the
# gh-host-token wrapper; missing or stale fails closed, never the PAT.
pr_rc=0
pr_feedback="$(timeout 600 rsi-pr-feedback --gh @ghApp@/bin/gh \
  --login jonathanmoregard \
  --owner jonathanmoregard --owner klaffat \
  --since "$(date -u -d '24 hours ago' +%Y-%m-%dT%H:%M:%SZ)")" || pr_rc=$?
if [ "$pr_rc" -ne 0 ]; then
  if [ "$pr_rc" -ne 3 ]; then
    msg="rsi-daily-review: rsi-pr-feedback failed rc=$pr_rc — continuing without PR feedback"
    echo "$msg" >&2
    logger -p user.warning -t rsi-daily-review "$msg" || true
  fi
  pr_feedback=""
fi
# Nothing to review: skip the model call rather than pay for a pass
# that can only search in vain.
if [ "$inputs_rc" -eq 3 ] && [ -z "$pr_feedback" ]; then
  echo "rsi-daily-review: no reflections and no PR feedback in the 24h window — skipping (no model call)"
  exit 0
fi
# Logged so each night's window is auditable next to the run.
printf '%s\n' "$inputs" | grep '/final.json' || true
override="$override

$inputs"
if [ -n "$pr_feedback" ]; then
  override="$override

$pr_feedback"
fi
# The prompt goes to claude on STDIN, not as an argv string. The
# kernel caps one argv string at 128 KiB (MAX_ARG_STRLEN), and the
# inventory above grows ~100 B per proposal: as an argument the run
# would die with E2BIG ("Argument list too long") once the sink got
# big enough. `claude --print` with no prompt argument reads the
# prompt from stdin. printf '%s' keeps the bytes identical to what
# the old `-p "$(cat ...)$override"` passed (the command
# substitution still strips prompt.md's trailing newlines).
printf '%s' "$(cat "$prompt_file")$override" > "$prompt_tmp"
# Size guard. Stdin has no 128 KiB cap, but a prompt this large
# means something is wrong (a runaway inventory or prompt.md) and
# would burn an Opus context on it. Fail loudly instead: stderr
# lands in review-agent.log, logger puts it in the journal, and the
# non-zero exit is the cron entry's failure signal. Today's prompt
# is ~23 KB; 256 KiB leaves room for ~2,000 more proposals.
prompt_max=262144
prompt_bytes="$(stat -c%s "$prompt_tmp")"
if [ "$prompt_bytes" -gt "$prompt_max" ]; then
  msg="rsi-daily-review: composed prompt is ${prompt_bytes} B (> ${prompt_max} B cap); refusing to run the model. Check prompt.md size and the proposal inventory under $(dirname "$dest")"
  echo "$msg" >&2
  logger -p user.err -t rsi-daily-review "$msg" || true
  exit 1
fi
echo "rsi-daily-review: start $(date -Is)"
# Memory-bound the model call when the user bus is reachable (same
# per-call cgroup pattern research-agent uses, commit 48447eb
# there). If the bus socket is absent (nobody logged in, no
# lingering) run plain — an unbounded 03:20 run beats a dead one,
# and the host now has swap+zram headroom.
scope=()
if [ -S "$XDG_RUNTIME_DIR/bus" ]; then
  scope=(systemd-run --user --scope --quiet -p MemoryMax=6G -p MemoryHigh=4G)
else
  echo "rsi-daily-review: no user bus; running without MemoryMax scope" >&2
fi
# This run is a machine session. The sentinel tells session-reflect
# (~/.claude/skills/session-reflect/reflect.sh) not to mint a
# reflection of it — otherwise tomorrow's review reads tonight's.
export CLAUDE_PIPELINE_INTERNAL=1
# --allowedTools only GRANTS permissions; it does not remove tools.
# The prompt carries untrusted transcript content, and global
# settings allow Bash and MCP servers, so without --tools the
# "read-only" run could still shell out or write files (2026-10-03:
# it Wrote two proposals straight into the sink, bypassing it).
# --tools is the tool surface; --strict-mcp-config with no
# --mcp-config loads no MCP servers.
rc=0
"${scope[@]}" timeout "${RSI_REVIEW_TIMEOUT:-3600}" \
  claude --model opus --print \
  --tools "Read,Glob,Grep" --strict-mcp-config \
  --allowedTools "Read Glob Grep" \
  -p < "$prompt_tmp" > "$raw" || rc=$?
if [ "$rc" -eq 124 ]; then
  echo "rsi-daily-review: claude timed out after ${RSI_REVIEW_TIMEOUT:-3600}s" >&2
  exit "$rc"
elif [ "$rc" -eq 137 ]; then
  echo "rsi-daily-review: killed rc=137 — likely MemoryMax OOM-kill in the scope" >&2
  exit "$rc"
elif [ "$rc" -ne 0 ]; then
  # rc can also originate from systemd-run scope setup (203 exec
  # failure etc.), not only claude itself — keep both in view.
  echo "rsi-daily-review: claude (or scope setup) exited rc=$rc" >&2
  exit "$rc"
fi
sink_rc=0
rsi-proposal-sink "$dest" < "$raw" || sink_rc=$?
if [ "$sink_rc" -ne 0 ]; then
  # Forensics land in the state dir, not ~/.claude/logs. That
  # directory's .gitignore covers logs/*.log and nothing else, so
  # the old .txt name left an UNTRACKED file in the live config
  # repo on every anomaly night — the same dirtying this whole
  # change exists to stop, just on a rarer schedule. Moving it out
  # of the repo entirely beats renaming it to .log: the content is
  # raw model output derived from untrusted transcripts and has no
  # business inside the config the harness reads.
  keep_dir="$HOME/.local/state/rsi-daily-review"
  keep="$keep_dir/rsi-raw-failed-$(date +%Y%m%dT%H%M%S).txt"
  mkdir -p "$keep_dir" \
    && cp "$raw" "$keep" \
    || echo "rsi-daily-review: could not preserve raw output to $keep" >&2
  if [ "$sink_rc" -eq 2 ]; then
    # Anomalies (rejects/truncation/missing-END) but the run itself
    # succeeded — keep forensics, don't fail the cron entry.
    echo "rsi-daily-review: sink reported anomalies; raw kept at $keep" >&2
  else
    echo "rsi-daily-review: sink failed rc=$sink_rc; raw kept at $keep" >&2
    exit "$sink_rc"
  fi
fi
echo "rsi-daily-review: done $(date -Is)"
