printf '%s|%s|%s\n' "${CLAUDE_PULL_REPO:-}" "${CLAUDE_PULL_STATE_ROOT:-}" \
  "${CLAUDE_PULL_UNIT:-}" > "${CLAUDE_PULL_STATE_ROOT:-/tmp}/handoff"
# ...and the PATH it was handed over with. A systemd system service's PATH
# holds none of these unless the unit's runtimeInputs add them, and the puller
# reads a missing `flock` (127) as "another run holds the lock" and a missing
# `getent` as "offline", both exiting 0 while the unit reports success.
for tool in flock getent git python3 sed grep; do
  if command -v "$tool" >/dev/null 2>&1; then
    printf '%s ok\n' "$tool"
  else
    printf '%s MISSING\n' "$tool"
  fi
done > "${CLAUDE_PULL_STATE_ROOT:-/tmp}/tools"
