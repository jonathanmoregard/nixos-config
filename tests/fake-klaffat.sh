set -euo pipefail
state="${KLAFFAT_LOCAL_GOOGLE_STATE_DIR:?}"
if [ "${1:-}" = migrate ]; then
  if [ -e "$state/hold-migration" ]; then
    printf 'entered\n' > "$state/migration-entered"
    while [ -e "$state/hold-migration" ]; do
      sleep 0.1
    done
  fi
  printf 'migrated\n' > "$state/migrated"
  exit 0
fi

required=0
[ -n "${KLAFFAT_GOOGLE_CLIENT_ID:-}" ] \
  && [ -n "${KLAFFAT_GOOGLE_CLIENT_SECRET:-}" ] \
  && required=1
microsoft=0
[ -n "${KLAFFAT_MS_CLIENT_ID:-}" ] \
  && [ -n "${KLAFFAT_MS_CLIENT_SECRET:-}" ] \
  && microsoft=1
unrelated=0
[ -n "${UNRELATED_SECRET:-}" ] && unrelated=1
mock=0
for name in @endpointOverrideNames@; do
  if printenv "$name" >/dev/null 2>&1; then
    mock=1
  fi
done
printf 'required=%s\nmicrosoft=%s\nunrelated=%s\nmock=%s\n' \
  "$required" "$microsoft" "$unrelated" "$mock" > "$state/evidence"

starts=0
if [ -f "$state/starts" ]; then
  starts=$(cat "$state/starts")
fi
starts=$((starts + 1))
printf '%s\n' "$starts" > "$state/starts"

if [ -e "$state/no-health" ]; then
  exec sleep infinity
fi
install -d "$state/http"
printf 'ok\n' > "$state/http/healthz"
cd "$state/http"
exec python3 -m http.server "${PORT:?}" --bind 127.0.0.1
