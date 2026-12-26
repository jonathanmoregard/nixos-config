url="$1"
budget="$2"
# scheme://host[:port][/path] → host, port (scheme default).
rest="${url#*://}"
authority="${rest%%/*}"
host="${authority%%:*}"
port="${authority##*:}"
if [ "$port" = "$authority" ]; then
  case "$url" in
    http://*) port=80 ;;
    *) port=443 ;;
  esac
fi
if ! [[ "$host" =~ ^[A-Za-z0-9.-]+$ && "$port" =~ ^[0-9]+$ ]]; then
  echo "wait-for-github: cannot parse host:port from '$url'; not waiting" >&2
  exit 0
fi
start=$SECONDS
round=$SECONDS
# Host and port reach the inner bash as $1/$2, never spliced into its source.
# shellcheck disable=SC2016
until timeout 5 bash -c ': </dev/tcp/$1/$2' _ "$host" "$port" 2>/dev/null; do
  # A round takes 7 s at most. A longer one was suspended, and Wi-Fi needs the
  # whole budget again after a resume.
  if [ $((SECONDS - round)) -gt 10 ]; then start=$SECONDS; fi
  round=$SECONDS
  if [ $((SECONDS - start)) -ge "$budget" ]; then
    echo "wait-for-github: $host:$port unreachable after $((SECONDS - start))s; minting anyway" >&2
    exit 0
  fi
  sleep 2
done
if [ $((SECONDS - start)) -gt 0 ]; then
  echo "wait-for-github: network reachable after $((SECONDS - start))s" >&2
fi
