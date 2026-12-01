set -euo pipefail
umask 0022
tmp=$(mktemp /var/lib/scraper-bearer/.token.XXXXXX)
# 32 bytes urandom → base64url (no '=' padding). ~43 ASCII chars,
# unambiguous in HTTP headers, no escape concerns.
head -c 32 /dev/urandom | base64 -w0 | tr -d '=' | tr '+/' '-_' > "$tmp"
chmod 0444 "$tmp"
mv "$tmp" /var/lib/scraper-bearer/token
echo "[scraper-bearer-init] token rotated"
