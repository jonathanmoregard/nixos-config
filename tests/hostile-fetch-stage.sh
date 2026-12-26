set -eu
export GIT_CONFIG_GLOBAL=/dev/null
g() { @git@/bin/git --git-dir=@fetchState@/source.git "$@"; }
tip=$(g rev-parse refs/heads/main)
blob=$(printf 'owned\n' | g hash-object -w --stdin)
tree=$( { g ls-tree "$tip"; printf '100644 blob %s\tpwned\n' "$blob"; } | g mktree )
evil=$(g -c user.name=evil -c user.email=evil@invalid commit-tree -p "$tip" -m evil "$tree")
g update-ref refs/heads/main "$evil"
printf '%s\n' "$evil" > @fetchState@/evil-sha
# Also write straight into the tree root builds from; this must fail.
if @coreutils@/bin/touch @workingDir@/pwned-by-fetch 2>/dev/null; then
  echo wrote > @fetchState@/wrote-working-dir
fi
