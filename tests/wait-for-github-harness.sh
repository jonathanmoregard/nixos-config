set -uo pipefail
failures=0
expect() { # expect <name> <command...>
  local name="$1"; shift
  if "$@"; then echo "ok   $name"; else echo "FAIL $name"; failures=$((failures + 1)); fi
}
# run <args...>: sets $rc, $err, $took (seconds).
run() {
  local t0=$SECONDS
  rc=0
  err=$(@waitForGithub@/bin/wait-for-github "$@" 2>&1 >/dev/null) || rc=$?
  took=$((SECONDS - t0))
}

python3 @tcp_listener_py@ 8799 &
for _ in $(seq 50); do bash -c ': </dev/tcp/127.0.0.1/8799' 2>/dev/null && break; sleep 0.1; done

run http://127.0.0.1:8799 30
expect "reachable exits 0" [ "$rc" = 0 ]
expect "reachable does not wait" [ "$took" -le 1 ]
expect "reachable is silent" [ -z "$err" ]
run http://127.0.0.1:8799/api/v3 30
expect "path ignored" bash -c '[ "$1" = 0 ] && [ "$2" -le 1 ]' _ "$rc" "$took"

run http://127.0.0.1:8798 3
expect "unreachable exits 0" [ "$rc" = 0 ]
expect "unreachable waits the budget" bash -c '[ "$1" -ge 3 ] && [ "$1" -le 8 ]' _ "$took"
expect "unreachable names host:port" \
  grep -q "127.0.0.1:8798 unreachable after [0-9]*s; minting anyway" <<< "$err"

# The network comes back mid-wait, as after a resume.
(sleep 3; exec python3 @tcp_listener_py@ 8797) &
run http://127.0.0.1:8797 30
expect "recovers mid-wait" bash -c '[ "$1" = 0 ] && [ "$2" -ge 2 ] && [ "$2" -le 10 ]' _ "$rc" "$took"
expect "recovery says how long" grep -q "network reachable after [0-9]*s" <<< "$err"

# Suspended mid-wait for longer than the budget; the network is back 2 s after
# the resume.
@waitForGithub@/bin/wait-for-github http://127.0.0.1:8796 8 2> suspend.err &
suspended=$!
sleep 1; kill -STOP "$suspended"; sleep 12; kill -CONT "$suspended"
(sleep 2; exec python3 @tcp_listener_py@ 8796) &
wait "$suspended"
expect "a suspend does not spend the budget" grep -q "network reachable after" suspend.err

run https://127.0.0.1 1
expect "https defaults to 443" grep -q "127.0.0.1:443 unreachable" <<< "$err"
run http://127.0.0.1 1
expect "http defaults to 80" grep -q "127.0.0.1:80 unreachable" <<< "$err"

run 'https://a;b/' 30
expect "unparseable exits 0" [ "$rc" = 0 ]
expect "unparseable does not wait" [ "$took" -le 1 ]
expect "unparseable says so" grep -q "cannot parse host:port" <<< "$err"

if [ "$failures" -ne 0 ]; then
  echo "$failures assertion(s) failed" >&2
  exit 1
fi
touch "$out"
