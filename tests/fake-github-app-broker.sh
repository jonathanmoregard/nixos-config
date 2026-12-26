state="$1"
read -r app_id installation_id repo_id
echo "$app_id $installation_id ${repo_id:-}" >> "$state/requests"
if grep -qx "$installation_id" "$state/fail" 2>/dev/null; then
  echo 'error: GitHub refused installation'
  exit 1
fi
selection=all
[ -z "${repo_id:-}" ] || selection=selected
printf '{"token":"tok-%s%s","expires_at":"2099-01-01T00:00:00Z","repository_selection":"%s","permissions":{}}\n' \
  "$installation_id" "${repo_id:+-$repo_id}" "$selection"
