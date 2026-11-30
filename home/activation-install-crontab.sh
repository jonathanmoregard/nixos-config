if [ -x /run/wrappers/bin/crontab ]; then
  /run/wrappers/bin/crontab "$HOME/.config/crontab"
fi
