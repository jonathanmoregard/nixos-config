set -euo pipefail
# Bounded so a hang fails the lane within a minute with rc=124 instead of
# burning the whole test timeout.
exec @coreutils@/bin/timeout 60 \
  @kitty@/bin/kitty +runpy "$(cat @configParseProbePy@)"
