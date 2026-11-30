target="${NETWORK_ONLINE_PROBE:-github.com:443}"
host="${target%:*}"
port="${target##*:}"
# Host and port travel as positional args, never spliced into the -c
# string, so an odd override cannot become shell code.
# shellcheck disable=SC2016
exec timeout 5 bash -c ': </dev/tcp/"$1"/"$2"' network-online "$host" "$port" 2>/dev/null
