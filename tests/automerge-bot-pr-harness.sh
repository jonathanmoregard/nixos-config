set -euo pipefail

# Stub gh: answers from STUB_* and logs a merge call to merge.log.
mkdir -p bin
cat > bin/gh <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *headRefName*) echo "$STUB_HEAD $STUB_CROSS" ;;
  *rules/branches*) if [[ "$STUB_RULES" == update ]]; then echo true; else echo false; fi ;;
  *"pr merge"*) echo merged >> merge.log ;;
  *createdAt*) echo "$STUB_CREATED" ;;
  *) echo "unexpected gh call: $*" >&2; exit 2 ;;
esac
STUB
chmod +x bin/gh
patchShebangs bin >/dev/null
export PATH="$PWD/bin:$PATH" GITHUB_REPOSITORY=owner/repo

now=$(date -u +%FT%TZ)
old=$(date -u -d '5 days ago' +%FT%TZ)
failures=0

# expect <name> <want-rc> <want-merged yes|no> <head> <cross> <rules> <created>
expect() {
  local name=$1 want_rc=$2 want_merged=$3 rc=0 merged=no
  rm -f merge.log
  STUB_HEAD=$4 STUB_CROSS=$5 STUB_RULES=$6 STUB_CREATED=$7 \
    bash @mergeScript@ 7 > out.log 2>&1 || rc=$?
  [[ -f merge.log ]] && merged=yes
  if [[ $rc == "$want_rc" && $merged == "$want_merged" ]]; then
    echo "ok   $name (rc=$rc merged=$merged)"
  else
    echo "FAIL $name: want rc=$want_rc merged=$want_merged, got rc=$rc merged=$merged"
    cat out.log
    failures=$((failures + 1))
  fi
}

expect "non-bot branch refused"        1 no  feat/x false update "$now"
expect "fork PR refused"               1 no  bot/x  true  update "$now"
expect "unprotected bot branch refused" 1 no bot/x  false none   "$now"
expect "fresh bot PR merges"           0 yes bot/x  false update "$now"
expect "stale bot PR merges and fails" 1 yes bot/x  false update "$old"

if (( failures > 0 )); then
  echo "$failures case(s) failed"
  exit 1
fi
# shellcheck disable=SC2154  # $out is set by the Nix builder
touch "$out"
