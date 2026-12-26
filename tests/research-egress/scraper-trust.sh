# Trust the lane's test CA in the scraper user's NSS database, where
# chromium looks for roots.
#   scraper-trust.sh <certutil> <ca.pem>
set -eu
certutil=$1
db=sql:$HOME/.pki/nssdb
mkdir -p "$HOME/.pki/nssdb"
"$certutil" -d "$db" -L >/dev/null 2>&1 || "$certutil" -d "$db" -N --empty-password
"$certutil" -d "$db" -A -n lane-test-ca -t C,, -i "$2"
