set -euo pipefail
encrypted=""
for argument in "$@"; do
  encrypted=$argument
done
mode=$(cat "$encrypted")
case "$mode" in
  valid)
    # The client id is public configuration and lives in the Klaffat
    # repo, not in agenix — the encrypted bundle carries the secret
    # alone. This is what the real klaffat-env.age has looked like since
    # the repo split public config out of it.
    printf '%s\n' \
      'KLAFFAT_GOOGLE_CLIENT_SECRET=TEST-google-secret' \
      'UNRELATED_SECRET=must-not-reach-server'
    ;;
  legacy-pair)
    # An older bundle that still carries a matching client id: accepted,
    # because it agrees with the public configuration.
    printf '%s\n' \
      'KLAFFAT_GOOGLE_CLIENT_ID=TEST-google-client.apps.googleusercontent.com' \
      'KLAFFAT_GOOGLE_CLIENT_SECRET=TEST-google-secret' \
      'UNRELATED_SECRET=must-not-reach-server'
    ;;
  mismatched-id)
    # A bundle whose client id contradicts the repo's public config:
    # refused, because the two sources disagree about which Google client
    # this is and guessing would pair a secret with the wrong client.
    printf '%s\n' \
      'KLAFFAT_GOOGLE_CLIENT_ID=OTHER-google-client.apps.googleusercontent.com' \
      'KLAFFAT_GOOGLE_CLIENT_SECRET=TEST-google-secret'
    ;;
  secretless)
    printf '%s\n' 'UNRELATED_SECRET=must-not-reach-server'
    ;;
  with-microsoft)
    # Microsoft is optional: its secret rides in the same bundle and its
    # id comes from public configuration, exactly like Google's.
    printf '%s\n' \
      'KLAFFAT_GOOGLE_CLIENT_SECRET=TEST-google-secret' \
      'KLAFFAT_MS_CLIENT_SECRET=TEST-microsoft-secret' \
      'UNRELATED_SECRET=must-not-reach-server'
    ;;
  malformed)
    printf '%s\n' \
      'KLAFFAT_GOOGLE_CLIENT_ID=TEST-google-client.apps.googleusercontent.com' \
      'KLAFFAT_GOOGLE_CLIENT_SECRET=bad value with spaces'
    ;;
  duplicate)
    printf '%s\n' \
      'KLAFFAT_GOOGLE_CLIENT_ID=one' \
      'KLAFFAT_GOOGLE_CLIENT_ID=two' \
      'KLAFFAT_GOOGLE_CLIENT_SECRET=TEST-google-secret'
    ;;
  fail) exit 23 ;;
  hang) sleep 30 ;;
  *) exit 24 ;;
esac
