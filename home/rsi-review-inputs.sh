sessions="${1:?usage: rsi-review-inputs <sessions-dir> <proposals-root>}"
proposals="${2:?usage: rsi-review-inputs <sessions-dir> <proposals-root>}"
max_bytes=32768
# awk 'NR<=12' rather than head: head closing the pipe early would
# SIGPIPE sort, which pipefail turns into a failed run.
mapfile -t newest < <(
  find -H "$sessions" -mindepth 2 -maxdepth 2 -type f -name final.json \
    -mmin -1440 -printf '%T@\t%s\t%p\n' 2>/dev/null \
    | sort -t "$(printf '\t')" -k1,1 -rn | awk 'NR<=12'
)
window=()
skipped=()
for row in "${newest[@]}"; do
  IFS=$'\t' read -r mtime size path <<<"$row"
  stamp="$(date -d "@${mtime%.*}" -Is)"
  if [ "$size" -gt "$max_bytes" ]; then
    skipped+=("- \`$path\` (${size} B, over 32 KiB — do not open)")
  else
    window+=("- \`$path\` (modified $stamp)")
  fi
done
echo "## Precomputed inputs (appended by the rsi-daily-review wrapper)"
echo
echo "### Step 2 window"
echo
if [ "${#window[@]}" -eq 0 ]; then
  echo "rsi-review-inputs: no readable reflections modified in the last 24h under $sessions" >&2
  echo "No reflections were modified in the last 24h: skip Step 2 and do not search for reflections."
else
  echo "The wrapper has already selected Step 2's candidates (top-level final.json, modified in the last 24h, newest first, at most 12). Use exactly this list: do not glob, grep or otherwise search for reflections. Apply Step 2's manifest checks to each entry."
  echo
  printf '%s\n' "${window[@]}"
fi
if [ "${#skipped[@]}" -gt 0 ]; then
  echo
  echo "Skipped for size — report these in your final summary, never open them:"
  echo
  printf '%s\n' "${skipped[@]}"
fi
echo
echo "### Existing proposal inventory"
echo
echo "Every proposal file under $proposals, with its status. Compare each candidate finding against these slugs first; read only the bodies that plausibly match, then apply Step 1 item 7's concrete-term search. Rejected entries are decisions and must not be regenerated."
echo
if [ -d "$proposals" ]; then
  find -H "$proposals" -type f -name '*.md' -printf '%P\n' | LC_ALL=C sort \
    | while IFS= read -r rel; do
        status="$(awk 'NR==1 && $0!="---" {exit} NR>1 && $0=="---" {exit} /^status:/ {sub(/^status:[ \t]*/, ""); print; exit}' "$proposals/$rel")"
        echo "- $rel — status: ${status:-unknown}"
      done
else
  echo "(no proposal sink at $proposals yet)"
fi
[ "${#window[@]}" -gt 0 ] || exit 3
