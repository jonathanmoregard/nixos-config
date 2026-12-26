# summaryCommand of lib/unit-failure.nix for security-batch-<name>: prints the
# record's summary. Runs as root after the run, so the runner-written
# summary.txt is read with the runner's own uid (a planted symlink cannot make
# root disclose a file), and only a fixed character set survives.
name="$1"
hint="$2"
result="${SERVICE_RESULT:-unknown}"
status="${EXIT_STATUS:-unknown}"

if [ "$result" = exit-code ]; then
  # timeout: a FIFO planted as summary.txt must not wedge the recorder.
  found=$(timeout -k 5 10 runuser -u "secbatch-$name" -- head -c 2000 "@stateRoot@/$name/latest/summary.txt" 2>/dev/null \
    | tr '\n' ' ' | tr -cd 'A-Za-z0-9 =:;,.@_>-' | head -c 200 || true)
  what="exit $status: ${found:-no summary.txt}"
else
  what="run did not finish ($result), no verdict"
fi
# The hook shows 300 chars of summary.
echo "security-batch $name: $what; $hint"
