set -eu
export HOME=$TMPDIR
# jobs-broker and agent-e2e-broker open these relative to their server.mts.
test -x @tree@/scripts/record-user-unit-failure
test -f @tree@/scripts/agent-e2e/agent_e2e.py
test -f @tree@/hooks/secret_redaction.py
for bin in @wrappers@; do
  echo "$bin: $(python3 -I @smoke_py@ "$bin")"
done
touch "$out"
