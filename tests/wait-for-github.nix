# wait-for-github — runtime harness for home/wait-for-github.nix, the
# bounded pre-mint network wait on gh-token.service. The build sandbox has
# loopback only, which is exactly the two cases that matter: a listening
# port (reachable, returns at once) and a closed one (GitHub not back yet
# after resume: gives up after the budget). Every path must exit 0 — the
# wait may delay the mint, never fail it.
#
# Run: nix build .#checks.x86_64-linux.wait-for-github -L
{ pkgs }:

let
  waitForGithub = import ../home/wait-for-github.nix { inherit pkgs; };
  bin = "${waitForGithub}/bin/wait-for-github";
in
pkgs.runCommand "wait-for-github-harness"
  {
    nativeBuildInputs = with pkgs; [ bash coreutils gnugrep python3 ];
  } ''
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
      err=$(${bin} "$@" 2>&1 >/dev/null) || rc=$?
      took=$((SECONDS - t0))
    }

    python3 -c 'import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 8799)); s.listen(16); time.sleep(600)' &
    for _ in $(seq 50); do bash -c ': </dev/tcp/127.0.0.1/8799' 2>/dev/null && break; sleep 0.1; done

    # Reachable: returns at once, says nothing.
    run http://127.0.0.1:8799 30
    expect "reachable exits 0" [ "$rc" = 0 ]
    expect "reachable does not wait" [ "$took" -le 1 ]
    expect "reachable is silent" [ -z "$err" ]
    # A path after the authority is ignored.
    run http://127.0.0.1:8799/api/v3 30
    expect "path ignored" bash -c '[ "$1" = 0 ] && [ "$2" -le 1 ]' _ "$rc" "$took"

    # Unreachable: waits out the budget, then exits 0 and names the target.
    run http://127.0.0.1:8798 3
    expect "unreachable exits 0" [ "$rc" = 0 ]
    expect "unreachable waits the budget" bash -c '[ "$1" -ge 3 ] && [ "$1" -le 8 ]' _ "$took"
    expect "unreachable names host:port" \
      grep -q "127.0.0.1:8798 unreachable after [0-9]*s; minting anyway" <<< "$err"

    # Network comes back mid-wait (the resume case): returns soon after,
    # well inside the budget, and says how long it waited.
    (sleep 3; exec python3 -c 'import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 8797)); s.listen(16); time.sleep(600)') &
    run http://127.0.0.1:8797 30
    expect "recovers mid-wait" bash -c '[ "$1" = 0 ] && [ "$2" -ge 2 ] && [ "$2" -le 10 ]' _ "$rc" "$took"
    expect "recovery says how long" grep -q "network reachable after [0-9]*s" <<< "$err"

    # No port: the scheme's default (https 443, http 80), both closed here.
    run https://127.0.0.1 1
    expect "https defaults to 443" grep -q "127.0.0.1:443 unreachable" <<< "$err"
    run http://127.0.0.1 1
    expect "http defaults to 80" grep -q "127.0.0.1:80 unreachable" <<< "$err"

    # Unparseable: no wait, exit 0, and the input never reaches a shell.
    run 'https://a;b/' 30
    expect "unparseable exits 0" [ "$rc" = 0 ]
    expect "unparseable does not wait" [ "$took" -le 1 ]
    expect "unparseable says so" grep -q "cannot parse host:port" <<< "$err"

    if [ "$failures" -ne 0 ]; then
      echo "$failures assertion(s) failed" >&2
      exit 1
    fi
    touch "$out"
  ''
