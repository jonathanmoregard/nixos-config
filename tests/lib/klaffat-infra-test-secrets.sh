mkdir -p "$out"

# The identity in-VM agenix decrypts with.
ssh-keygen -q -t ed25519 -N "" -C "klaffat-infra test identity" \
  -f "$out/id_ed25519"
pub="$(cat "$out/id_ed25519.pub")"

# klaffat-demo-host-key must be a REAL private key: klaffat-infra-install
# derives the public half from it with `ssh-keygen -y`, so a dummy string
# would pass the "is it 0400 root" assertion while failing the only thing
# the secret is for.
ssh-keygen -q -t ed25519 -N "" -C "klaffat-demo test host key" \
  -f "$out/demo_host_key"
age -r "$pub" -o "$out/klaffat-demo-host-key.age" < "$out/demo_host_key"
rm -f "$out/demo_host_key"

# github-token is what the lane's http origin (lighttpd + git-http-backend,
# basic auth) expects as the password for user x-access-token — so the
# credential-helper path is exercised for real, not asserted by string.
for n in hcloud-token cloudflare-api-token state-passphrase \
         aws-access-key-id aws-secret-access-key github-token; do
  printf 'TEST-%s' "$n" | age -r "$pub" -o "$out/klaffat-$n.age"
done

# A syntactically real Nix signing key, so `nix key convert-secret-to-public`
# and `nix store sign --key-file` have something valid to chew on.
nix --extra-experimental-features nix-command \
  key generate-secret --key-name klaffat-demo-test-1 > "$out/signing-key"
age -r "$pub" -o "$out/klaffat-nix-signing-key.age" < "$out/signing-key"
rm -f "$out/signing-key"
