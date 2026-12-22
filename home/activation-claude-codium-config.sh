codium=@codiumDir@
live=@live@

$DRY_RUN_CMD mkdir -p "$codium/skills"

# Links only onto an empty slot or an existing symlink. `ln -sfn X real-dir`
# creates real-dir/X and exits 0, and a real .claude.json would hold state
# that the next `ln -sfn` deletes. A refusal costs one entry; failing
# activation would fail the whole deploy.
link_inherited() {
  if [ -e "$2" ] && [ ! -L "$2" ]; then
    echo "claude-codium: $2 exists and is not a symlink; leaving it" \
         "alone and NOT inheriting $1. Move it aside to restore the" \
         "link." >&2
    return 0
  fi
  # -T: a real directory in the way is an error, not a nested link.
  $DRY_RUN_CMD ln -sfnT "$1" "$2"
}

for entry in @linkedFromLive@; do
  link_inherited "$live/$entry" "$codium/$entry"
done

# The MCP servers are registered in $HOME/.claude.json, shared with terminal
# sessions so both use one server set. Transcripts stay apart: they live in
# projects/ inside each config directory.
link_inherited @claude_json@ "$codium/.claude.json"

# CLAUDE.md is declared, so it does overwrite a stray file: the editor's rules
# must not change between deploys, and local.md takes session additions. A
# failure is reported, not fatal.
if ! $DRY_RUN_CMD ln -sfnT @codiumClaudeMd@ "$codium/CLAUDE.md"; then
  echo "claude-codium: could not write $codium/CLAUDE.md; an editor" \
       "session will fall back to the global rules only." >&2
fi

# The user's file, so only seeded when absent; CLAUDE.md imports it.
if [ ! -e "$codium/local.md" ]; then
  $DRY_RUN_CMD install -m 0644 @codiumLocalSeed@ "$codium/local.md"
fi

# skills/ is assembled, not replaced. A link is swept when its target is gone
# or sits in a store path this generation does not declare (a removed skill's
# store target stays valid, so it never dangles). Judging each link spares
# links the user made by hand into their own repos. While ~/.claude/skills is
# unpopulated, inherited links dangle and are swept; the next activation
# re-links them. Real directories are skills written in place, never touched.
declaredStore=@declaredSkills@

for link in "$codium/skills"/*; do
  [ -L "$link" ] || continue
  # readlink, not realpath: ~/.claude/skills entries are themselves store
  # links, so resolving would make every inherited skill look like ours.
  # `|| true`: under set -e a failed read would abort activation; an empty
  # target is kept below.
  target=$(readlink "$link" || true)
  case "$target" in
    # Declared now: an unchanged declaration keeps the same store path.
    "$declaredStore"/*) continue ;;
    # Ours, from a generation whose declared set still had it.
    /nix/store/*)
      $DRY_RUN_CMD rm -f "$link"
      continue
      ;;
  esac
  # Anything else is swept only once it no longer resolves.
  if [ -e "$link" ]; then continue; fi
  $DRY_RUN_CMD rm -f "$link"
done

for src in @skillSources@; do
  [ -d "$src" ] || continue
  for skill in "$src"/*; do
    # -d follows symlinked skills and skips broken links and README.md.
    [ -d "$skill" ] || continue
    name=$(basename "$skill")
    # A real directory of the same name is a skill being written live; it wins.
    if [ -e "$codium/skills/$name" ] && [ ! -L "$codium/skills/$name" ]; then
      continue
    fi
    # -T so that if the guard above is ever weakened, a real directory
    # in the way is an error rather than a silently nested link.
    $DRY_RUN_CMD ln -sfnT "$skill" "$codium/skills/$name"
  done
done
