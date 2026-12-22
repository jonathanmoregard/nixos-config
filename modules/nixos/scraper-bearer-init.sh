set -euo pipefail
umask 0077
tmp=$(mktemp /var/lib/scraper-bearer/.token.XXXXXX)
# 32 random bytes as unpadded base64url: safe in HTTP headers.
head -c 32 /dev/urandom | base64 -w0 | tr -d '=' | tr '+/' '-_' > "$tmp"
# Readers: the owner (the host MCP, and the scraper VM's scraper user, which
# has the same uid) and the scraper-bearer group (research-broker). Nobody
# else: the bearer lets its holder render any URL with no gate.
chown "$BEARER_OWNER:scraper-bearer" "$tmp"
chmod 0440 "$tmp"
mv "$tmp" /var/lib/scraper-bearer/token
echo "[scraper-bearer-init] token rotated"
