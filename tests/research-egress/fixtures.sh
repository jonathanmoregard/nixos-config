# Test PKI and ssh keys for vm-research-egress: world-readable in the
# store, authenticating nowhere.
#   fixtures.sh <out> <SAN name>...
set -eu
out=$1
shift
mkdir -p "$out"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
  -subj /CN=lane-test-ca -keyout "$out/ca.key" -out "$out/ca.pem" \
  -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign
openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=lane-upstream \
  -keyout "$out/leaf.key" -out leaf.csr
sans=""
for n in "$@"; do sans="${sans:+$sans,}DNS:$n"; done
printf 'subjectAltName=%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\nkeyUsage=digitalSignature\n' \
  "$sans" > ext
openssl x509 -req -in leaf.csr -CA "$out/ca.pem" -CAkey "$out/ca.key" -CAcreateserial \
  -days 3650 -extfile ext -out "$out/leaf.pem"
ssh-keygen -q -t ed25519 -N "" -C lane-research-vm-host -f "$out/agent_host"
ssh-keygen -q -t ed25519 -N "" -C research-agent-host-key -f "$out/client"
