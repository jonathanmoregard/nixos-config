#!/usr/bin/env bash
# Fails when a doc, skill or comment references a `nix run .#<attr>` the flake
# does not resolve; eval and build never see documentation.
# Each unique attribute is checked with `nix eval --apply 'x: null'`, which
# realizes nothing.
#
# Usage: scripts/check-docs-commands.sh [extra-root ...]
# Extra roots (CI passes ~/.claude) are appended to the defaults; missing ones
# are skipped. Exit 1 when a reference is stale, each listed with file:line.
set -euo pipefail

# proposals/ is excluded: archival records that quote dead syntax on purpose.
ROOTS=(
  CLAUDE.md
  docs
  home
  hosts
  modules
  scripts
)
for arg in "$@"; do
  if [ -e "$arg" ]; then
    ROOTS+=("$arg")
  else
    echo "check-docs-commands: skipping non-existent root: $arg" >&2
  fi
done

# file:line:`nix run .#<attr>`, so a failure points at the source line. This
# script is excluded, since its comments quote examples. A trailing dot is not
# matched, so placeholder syntax like `.#agenix-rekey.x86_64-linux.<cmd>` is
# captured without the orphan dot.
mapfile -t HITS < <(
  grep -rEHno \
    --exclude="$(basename "$0")" \
    'nix run \.#[a-zA-Z0-9_-]+(\.[a-zA-Z0-9_-]+)*' "${ROOTS[@]}" 2>/dev/null \
    || true
)

if [ "${#HITS[@]}" -eq 0 ]; then
  echo "check-docs-commands: no 'nix run .#' references found in ${ROOTS[*]}"
  exit 0
fi

# Unique attributes for eval, file:line kept for the failure path. Both arrays
# are initialised: under `set -u`, `${#ATTR_FAIL[@]}` on a never-assigned
# array trips.
declare -A ATTR_OK=()
declare -A ATTR_FAIL=()
ATTRS=()
for hit in "${HITS[@]}"; do
  # hit looks like: path/to/file.md:42:nix run .#foo.bar
  attr="${hit##*nix run .#}"
  ATTRS+=("$attr")
done

mapfile -t UNIQUE < <(printf '%s\n' "${ATTRS[@]}" | sort -u)

echo "check-docs-commands: validating ${#UNIQUE[@]} unique attribute(s) across ${#HITS[@]} reference site(s)..."

# Probe the chain `nix run` walks: the flake root, then apps.<system>,
# packages.<system>, legacyPackages.<system>. A plain `nix eval .#X` checks
# only the root and would flag `.#feature-vm`.
SYSTEM="${NIX_SYSTEM:-x86_64-linux}"
PROBE_PREFIXES=(
  "apps.${SYSTEM}."
  "packages.${SYSTEM}."
  "legacyPackages.${SYSTEM}."
  ""
)

for attr in "${UNIQUE[@]}"; do
  found=0
  for prefix in "${PROBE_PREFIXES[@]}"; do
    if nix eval ".#${prefix}${attr}" --apply 'x: null' >/dev/null 2>&1; then
      found=1
      break
    fi
  done
  if [ "$found" -eq 1 ]; then
    ATTR_OK["$attr"]=1
    echo "  ok    $attr"
  else
    ATTR_FAIL["$attr"]=1
    echo "  STALE $attr" >&2
  fi
done

if [ "${#ATTR_FAIL[@]}" -eq 0 ]; then
  echo "check-docs-commands: all references resolve."
  exit 0
fi

echo >&2
echo "check-docs-commands: ${#ATTR_FAIL[@]} stale reference(s) found:" >&2
for hit in "${HITS[@]}"; do
  attr="${hit##*nix run .#}"
  if [ -n "${ATTR_FAIL[$attr]:-}" ]; then
    echo "  $hit" >&2
  fi
done
echo >&2
echo "Fix the reference (rename to the current attribute) or restore the" >&2
echo "attribute. Background: proposals/2026-06-25-cross-repo-skill-staleness.md" >&2
exit 1
