set -eu
runs=$(mktemp -d)
mkdir "$runs/run-1"
printf 'harmless transcript line\n' > "$runs/run-1/notes.txt"
# The path scrub.mts resolves: ../../scripts/agent-e2e/agent_e2e.py from the server.
python3 -I @server_dir@/../../scripts/agent-e2e/agent_e2e.py scrub --require-redaction "$runs"
if [ "$(cat "$runs/run-1/notes.txt")" != "harmless transcript line" ]; then
  echo "scrub rewrote a harmless file: $(cat "$runs/run-1/notes.txt")" >&2
  exit 1
fi
touch "$out"
