dir="${OFFLINE_AI_ZIM_DIR:-@corpus@/kiwix}"
port="${OFFLINE_AI_LIBRARY_PORT:-@libraryPort@}"
shopt -s nullglob
good=()
for zim in "$dir"/*.zim; do
  if zimdump info -- "$zim" > /dev/null 2>&1; then
    good+=("$zim")
  else
    echo "skipping unreadable archive: $zim" >&2
  fi
done
if [ "${#good[@]}" -eq 0 ]; then
  echo "no readable .zim archive in $dir; fetch some with: offline-ai library fetch" >&2
  exit 1
fi
exec kiwix-serve --address 127.0.0.1 --port "$port" "${good[@]}"
