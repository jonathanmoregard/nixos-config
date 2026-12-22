mkdir -p "$HOME/Repos"
mkdir -p "$HOME/.local/share"

clone_if_missing() {
  local repo="$1"
  local dir="$2"
  if [ ! -d "$dir" ]; then
    GIT_TERMINAL_PROMPT=0 GIT_ASKPASS="" SSH_ASKPASS="" \
      @git@/bin/git clone "git@github.com:jonathanmoregard/$repo.git" "$dir" 2>/dev/null \
    || GIT_TERMINAL_PROMPT=0 GIT_ASKPASS="" SSH_ASKPASS="" \
         @git@/bin/git clone "https://github.com/jonathanmoregard/$repo.git" "$dir" 2>/dev/null \
    || true
  fi
}

# router-services.nix sets the units' WorkingDirectory here; uv creates the
# venv beside it on first run.
clone_if_missing router-agent "$HOME/.local/share/router-agent"

clone_if_missing autodoro "$HOME/Repos/autodoro"
clone_if_missing intender "$HOME/Repos/intender"
clone_if_missing weekend "$HOME/Repos/weekend"
clone_if_missing nixos-config "$HOME/Repos/nixos-config"
clone_if_missing artcraft "$HOME/Repos/artcraft"
clone_if_missing claude-code "$HOME/Repos/claude-code"
clone_if_missing claude-exam "$HOME/Repos/claude-exam"
clone_if_missing jhana "$HOME/Repos/jhana"
clone_if_missing jonathan-claude-marketplace "$HOME/Repos/jonathan-claude-marketplace"
clone_if_missing survival-corpus "$HOME/Repos/survival-corpus"
clone_if_missing superpowers "$HOME/Repos/superpowers"
clone_if_missing everything-claude-code "$HOME/Repos/everything-claude-code"
