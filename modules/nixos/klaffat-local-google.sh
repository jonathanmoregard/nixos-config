set -euo pipefail
usage() {
  echo "usage: klaffat-local-google start <klaffat-worktree> | status | stop" >&2
  exit 2
}
[ "$#" -ge 1 ] || usage
action=$1
shift
case "$action" in
  start)
    [ "$#" -eq 1 ] || usage
    requested=$1
    worktree=$(readlink -e -- "$requested") || {
      echo "klaffat-local-google: worktree does not exist: $requested" >&2
      exit 2
    }
    root=$(readlink -e -- @worktreeRoot@) || {
      echo "klaffat-local-google: worktree root does not exist" >&2
      exit 2
    }
    relative="${worktree#"$root"/}"
    case "$worktree" in
      "$root"/klaffat-*) ;;
      *)
        echo "klaffat-local-google: expected an immediate klaffat-* child of $root" >&2
        exit 2
        ;;
    esac
    if [[ "$relative" == */* ]]; then
      echo "klaffat-local-google: expected an immediate klaffat-* child of $root" >&2
      exit 2
    fi
    origin=$(git -C "$worktree" config --get remote.origin.url 2>/dev/null || true)
    case "$origin" in
      @acceptedOriginPatterns@) ;;
      *)
        echo "klaffat-local-google: '$worktree' is not a Klaffat worktree (unexpected origin)" >&2
        exit 2
        ;;
    esac
    selector=@selectionFile@
    install -d -m 0700 "$(dirname "$selector")"
    exec 8>"$selector.lock"
    chmod 0600 "$selector.lock"
    flock --exclusive 8
    @buildProgram@ "$worktree"
    [ -x "$worktree/@expectedBinary@" ] || {
      echo "klaffat-local-google: build did not produce @expectedBinary@" >&2
      exit 1
    }
    selector_tmp=$(mktemp "$(dirname "$selector")/worktree.XXXXXX")
    trap 'rm -f -- "$selector_tmp"' EXIT
    printf '%s\n' "$worktree" > "$selector_tmp"
    chmod 0600 "$selector_tmp"
    mv -f -- "$selector_tmp" "$selector"
    trap - EXIT
    # Cancel every previous state, including an in-flight activation,
    # before checking the fixed IPv4 listener. A static unit that has
    # never been loaded can make stop return non-zero, so verify the
    # resulting state instead of trusting that return code alone.
    systemctl stop @serviceName@.service 2>/dev/null || true
    stopped_state=$(systemctl show --property=ActiveState --value @serviceName@.service 2>/dev/null || true)
    case "$stopped_state" in
      ""|inactive|failed) ;;
      *)
        echo "klaffat-local-google: could not stop the previous service activation" >&2
        exit 1
        ;;
    esac
    if (exec 9<>/dev/tcp/127.0.0.1/@port@) 2>/dev/null; then
      echo "klaffat-local-google: port @port@ is already in use — refusing to start" >&2
      exit 1
    fi
    if (exec 9<>/dev/tcp/::1/@port@) 2>/dev/null; then
      echo "klaffat-local-google: IPv6 localhost port @port@ is already in use — refusing to start" >&2
      exit 1
    fi

    # A never-started static unit is discoverable but not yet loaded;
    # reset-failed returns non-zero in that healthy first-start state.
    # Start below remains mandatory and carries the real auth/error
    # signal.
    systemctl reset-failed @serviceName@.service 2>/dev/null || true
    if ! systemctl start @serviceName@.service; then
      echo "klaffat-local-google: service did not become healthy; run: systemctl status @serviceName@.service" >&2
      exit 1
    fi
    if [ "$(systemctl show --property=ActiveState --value @serviceName@.service 2>/dev/null || true)" != active ]; then
      echo "klaffat-local-google: service stopped after becoming healthy; run: systemctl status @serviceName@.service" >&2
      exit 1
    fi
    # systemctl start returns only after ExecStartPost proves that the
    # main process itself owns 127.0.0.1:@port@ and serves health.
    echo "Klaffat with real Google Calendar is ready: http://localhost:@port@"
    exit 0
    ;;
  status)
    [ "$#" -eq 0 ] || usage
    systemctl --no-pager status @serviceName@.service
    ;;
  stop)
    [ "$#" -eq 0 ] || usage
    systemctl stop @serviceName@.service
    ;;
  *) usage ;;
esac
