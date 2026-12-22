prompt_file="$HOME/.claude/recursive-self-improvement/config/prompt.md"
# Proposals land in the state-dir sink, not in ~/.claude, the live config the
# harness reads. Full path, not the compatibility symlink under ~/.claude,
# which a fresh machine lacks.
dest="$HOME/.local/state/claude-proposals/rsi"
config_file="$HOME/.claude/recursive-self-improvement/config/config.json"
# Component gate, first. A missing file, missing key or bad JSON reads as off.
# jq's exit status is the gate: `jq -r` renders the string "true" like boolean
# true, so a shell comparison would accept it.
if ! [ -r "$config_file" ] \
  || ! jq -e '.components.daily_review == true' "$config_file" >/dev/null 2>&1; then
  echo "rsi-daily-review: components.daily_review is not boolean true in $config_file — skipping (no model call)"
  exit 0
fi
# claude is not in runtimeInputs (it lives in the user profile and
# self-updates), so fail loudly when PATH lacks it.
command -v claude >/dev/null 2>&1 || {
  echo "rsi-daily-review: claude not resolvable on PATH" >&2
  exit 127
}
if [ ! -r "$prompt_file" ]; then
  echo "rsi-daily-review: prompt file missing/unreadable: $prompt_file" >&2
  exit 1
fi
# Create the sink before the hour-long model call, so a missing state dir fails
# early. No -m 700: with -p it reaches only the leaf (SC2174), and the sink's
# 0600 file mode is the boundary.
mkdir -p "$dest" || {
  echo "rsi-daily-review: cannot create proposal sink $dest" >&2
  exit 1
}
# The timer environment may lack XDG_RUNTIME_DIR, and mktemp and the bus check
# below need it.
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
# Raw model output derives from untrusted transcripts: keep it in the per-user
# tmpfs when available.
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
inputs_rc=0
inputs="$(rsi-review-inputs "$HOME/.claude/reflections/sessions" \
  "$(dirname "$dest")")" || inputs_rc=$?
if [ "$inputs_rc" -ne 0 ] && [ "$inputs_rc" -ne 3 ]; then
  echo "rsi-daily-review: rsi-review-inputs failed rc=$inputs_rc" >&2
  exit "$inputs_rc"
fi
# PR review feedback is optional: a gh outage, missing auth or a timeout costs
# this input, never the review.
pr_rc=0
pr_feedback="$(timeout 600 rsi-pr-feedback --gh @ghApp@/bin/gh \
  --login jonathanmoregard \
  --owner jonathanmoregard \
  --since "$(date -u -d '24 hours ago' +%Y-%m-%dT%H:%M:%SZ)")" || pr_rc=$?
if [ "$pr_rc" -ne 0 ]; then
  if [ "$pr_rc" -ne 3 ]; then
    msg="rsi-daily-review: rsi-pr-feedback failed rc=$pr_rc — continuing without PR feedback"
    echo "$msg" >&2
    logger -p user.warning -t rsi-daily-review "$msg" || true
  fi
  pr_feedback=""
fi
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
# The prompt goes to claude on stdin: one argv string is capped at 128 KiB
# (MAX_ARG_STRLEN), and the inventory grows with every proposal. `claude
# --print` without a prompt argument reads stdin.
printf '%s' "$(cat "$prompt_file")$override" > "$prompt_tmp"
# Stdin has no cap, but a prompt this large means a runaway inventory or
# prompt.md and would burn an Opus context: fail loudly instead.
prompt_max=262144
prompt_bytes="$(stat -c%s "$prompt_tmp")"
if [ "$prompt_bytes" -gt "$prompt_max" ]; then
  msg="rsi-daily-review: composed prompt is ${prompt_bytes} B (> ${prompt_max} B cap); refusing to run the model. Check prompt.md size and the proposal inventory under $(dirname "$dest")"
  echo "$msg" >&2
  logger -p user.err -t rsi-daily-review "$msg" || true
  exit 1
fi
echo "rsi-daily-review: start $(date -Is)"
# Memory-bound the model call when the user bus is reachable; without one, an
# unbounded run beats a dead one.
scope=()
if [ -S "$XDG_RUNTIME_DIR/bus" ]; then
  scope=(systemd-run --user --scope --quiet -p MemoryMax=6G -p MemoryHigh=4G)
else
  echo "rsi-daily-review: no user bus; running without MemoryMax scope" >&2
fi
# A machine session: the sentinel tells session-reflect not to reflect on it,
# or tomorrow's review would read tonight's.
export CLAUDE_PIPELINE_INTERNAL=1
# --allowedTools only grants permissions; it removes no tools. The prompt
# carries untrusted transcripts and global settings allow Bash and MCP, so
# --tools sets the surface, and --strict-mcp-config without --mcp-config loads
# no MCP servers.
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
  # Forensics go to the state dir, not ~/.claude/logs: raw model output from
  # untrusted transcripts does not belong in the config the harness reads.
  keep_dir="$HOME/.local/state/rsi-daily-review"
  keep="$keep_dir/rsi-raw-failed-$(date +%Y%m%dT%H%M%S).txt"
  mkdir -p "$keep_dir" \
    && cp "$raw" "$keep" \
    || echo "rsi-daily-review: could not preserve raw output to $keep" >&2
  if [ "$sink_rc" -eq 2 ]; then
    # Anomalies, but the run succeeded: keep forensics, do not fail the unit.
    echo "rsi-daily-review: sink reported anomalies; raw kept at $keep" >&2
  else
    echo "rsi-daily-review: sink failed rc=$sink_rc; raw kept at $keep" >&2
    exit "$sink_rc"
  fi
fi
echo "rsi-daily-review: done $(date -Is)"
