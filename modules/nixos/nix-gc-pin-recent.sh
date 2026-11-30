days=@days@
cutoff=$(( $(date +%s) - days * 86400 ))

rm -rf -- @rootsDir@
mkdir -p -- @rootsDir@

# registrationTime is when the path became valid in this store
# (built or substituted). `nix path-info --all` is the supported
# read of it; no direct db.sqlite access.
nix --extra-experimental-features nix-command \
  path-info --all --json --json-format 1 \
  | jq -r --argjson cutoff "$cutoff" \
      'to_entries[] | select(.value.registrationTime >= $cutoff) | .key' \
  | xargs -r ln -s -t @rootsDir@ --

pinned=$(find @rootsDir@ -mindepth 1 -maxdepth 1 | wc -l)
echo "nix-gc-pin-recent: rooted $pinned paths registered in the last $days days"
