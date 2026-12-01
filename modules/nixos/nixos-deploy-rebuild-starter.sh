set -euo pipefail
marker=$1
shift
printf 'started\n' > "$marker"
exec "$@"
