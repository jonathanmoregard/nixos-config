set -eu
@testClaude@/bin/claude \
  --model haiku --max-turns 20 --print score-proposals &
claude_pid=$!
trap 'kill "$claude_pid" 2>/dev/null || true' EXIT
@testCodex@/bin/codex resume "$1"
