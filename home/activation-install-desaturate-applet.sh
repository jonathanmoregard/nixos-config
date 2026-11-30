APPLET_DIR="$HOME/.local/share/cinnamon/applets/desaturate-all@hkoosha"
if [ ! -d "$APPLET_DIR" ]; then
  mkdir -p "$(dirname "$APPLET_DIR")"
  @git@/bin/git clone --depth 1 --filter=blob:none --sparse \
    https://github.com/linuxmint/cinnamon-spices-applets.git /tmp/cinnamon-spices-tmp 2>/dev/null || true
  if [ -d /tmp/cinnamon-spices-tmp ]; then
    cd /tmp/cinnamon-spices-tmp && @git@/bin/git sparse-checkout set "desaturate-all@hkoosha"
    cp -r /tmp/cinnamon-spices-tmp/"desaturate-all@hkoosha" "$APPLET_DIR" 2>/dev/null || true
    rm -rf /tmp/cinnamon-spices-tmp
  fi
fi
