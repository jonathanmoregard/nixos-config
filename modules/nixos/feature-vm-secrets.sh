mkdir -p "$out"
ssh-keygen -q -t ed25519 -N "" -C "feature-vm fixture identity" -f "$out/id_ed25519"
pub="$(cat "$out/id_ed25519.pub")"
for n in $names; do
  printf 'feature-vm-fixture-%s' "$n" | age -r "$pub" -o "$out/$n.age"
done
