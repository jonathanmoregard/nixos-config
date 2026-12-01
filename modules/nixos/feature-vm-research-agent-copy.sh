dest=/home/jonathan/Repos/research-agent
mkdir -p "$dest"
rsync -a --delete --chown=jonathan:users \
  --exclude=.venv --exclude=__pycache__ \
  --exclude=/reports/_quarantine/ \
  /mnt/research-agent-src/ "$dest/"
mkdir -p "$dest/reports/_quarantine"
chown jonathan:users "$dest" "$dest/reports" "$dest/reports/_quarantine"
