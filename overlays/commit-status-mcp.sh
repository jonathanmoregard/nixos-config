# shellcheck shell=bash
# shellcheck disable=SC2154 # $out comes from stdenv.
# Sourced by commit-status-mcp's installPhase and installCheckPhase
# (overlays/source-mcp-servers.nix). The derivation sets CS_NODE, CS_SCHEMA and
# CS_TOOL_PATH; makeWrapper comes from its nativeBuildInputs, $out from stdenv.

# Node refuses to strip types from a .mts under node_modules, so the package
# directory, its node_modules included, lives in share/. server.mts reads the
# verdict schema at ../../skills/... relative to itself, so it ships there.
# Every top-level <name>.mts other than server.mts is a hook, installed as
# claude-<name>; claude-config settings.json runs them from
# /run/current-system/sw/bin. The bins come from the entry files, not from a
# list kept here: claude-config's commit-status-settings test pins every
# settings.json reference to an entry file, both ways. The server runs every
# git inside bubblewrap and refuses without it, so CS_TOOL_PATH (both) comes
# from the package, not from the session's PATH.
install_commit_status() {
  local share="$out/share/commit-status-mcp" file entry
  mkdir -p "$share" "$out/bin"
  cp -r ./. "$share/"
  install -Dm444 "$CS_SCHEMA" "$out/skills/advice-refine-test-loop/verdict-schema.json"
  for file in "$share"/*.mts; do
    entry=$(basename "$file" .mts)
    [ "$entry" = server ] && continue
    makeWrapper "$CS_NODE" "$out/bin/claude-$entry" --add-flags "$file"
  done
  makeWrapper "$CS_NODE" "$out/bin/commit-status-mcp" \
    --add-flags "$share/server.mts" --prefix PATH : "$CS_TOOL_PATH"
}

# The built server answers initialize, which loads the verdict schema, and the
# PATH its wrapper hands node finds the package's own bwrap and git. CI builds
# tuxedo's toplevel, which contains this package, so a server that would die
# at startup or run the session's bwrap and git fails CI instead.
check_commit_status() {
  local request reply decoy wrapped tool dir expected found
  local -a dirs
  request='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"install-check","version":"0"}}}'
  reply=$(printf '%s\n' "$request" | timeout 30 "$out/bin/commit-status-mcp" 2>&1) || true
  case "$reply" in
    *'"serverInfo":{"name":"artl-verdict"'*) ;;
    *)
      echo "commit-status-mcp did not answer initialize: $reply" >&2
      return 1
      ;;
  esac
  # A preload prints the PATH node starts with and exits before server.mts runs.
  # A decoy bwrap and git sit first on the caller's PATH, as a session's own
  # would, so only a wrapper that puts the package's copies ahead passes.
  decoy=$(mktemp -d)
  for tool in bwrap git; do
    printf '#!/bin/sh\nexit 1\n' > "$decoy/$tool"
    chmod +x "$decoy/$tool"
  done
  wrapped=$(PATH="$decoy:$PATH" \
    NODE_OPTIONS='--import=data:text/javascript,console.log(process.env.PATH);process.exit(0)' \
    "$out/bin/commit-status-mcp")
  for tool in bwrap git; do
    expected=
    IFS=: read -ra dirs <<< "$CS_TOOL_PATH"
    for dir in "${dirs[@]}"; do
      [ -x "$dir/$tool" ] && expected="$dir/$tool" && break
    done
    found=$(PATH=$wrapped command -v "$tool") || found=
    if [ -z "$expected" ] || [ "$found" != "$expected" ]; then
      echo "commit-status-mcp runs $tool from '${found:-nowhere}', not '$expected'" >&2
      return 1
    fi
  done
}
