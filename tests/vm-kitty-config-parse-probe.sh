set -euo pipefail
# Bounded so a future hang fails the lane in a minute with a clear
# rc=124 instead of burning the whole test timeout.
exec @coreutils@/bin/timeout 60 \
  @kitty@/bin/kitty +runpy "$(cat @configParseProbePy@)"
