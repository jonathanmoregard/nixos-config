printf '%s|%s|%s\n' "${CLAUDE_PULL_REPO:-}" "${CLAUDE_PULL_STATE_ROOT:-}" \
  "${CLAUDE_PULL_UNIT:-}" > "${CLAUDE_PULL_STATE_ROOT:-/tmp}/handoff"
# ...and the PATH it was handed over with. The real puller needs these, and
# a systemd system service inherits a PATH that holds none of them unless
# the unit's runtimeInputs say so: measured 2026-10-27, `flock` was missing
# and the puller read `command not found` (127) as "another run holds the
# lock", exiting 0 — a tick that skips forever while the unit reports
# success. `getent` is the same shape found in review a day later: its
# absence reads as "the host is offline", which also exits 0 and also
# bypasses the alert counter. This file is what makes either regression
# fail the lane.
for tool in flock getent git python3 sed grep; do
  if command -v "$tool" >/dev/null 2>&1; then
    printf '%s ok\n' "$tool"
  else
    printf '%s MISSING\n' "$tool"
  fi
done > "${CLAUDE_PULL_STATE_ROOT:-/tmp}/tools"
