# Desaturate-all applet config
mkdir -p "$HOME/.config/cinnamon/spices/desaturate-all@hkoosha"
DESAT_CFG="$HOME/.config/cinnamon/spices/desaturate-all@hkoosha/desaturate-all@hkoosha.json"
rm -f "$DESAT_CFG"
cat > "$DESAT_CFG" << 'DESAT_EOF'
@json@
DESAT_EOF

# Grouped-window-list pinned apps
mkdir -p "$HOME/.config/cinnamon/spices/grouped-window-list@cinnamon.org"
GWL_CFG="$HOME/.config/cinnamon/spices/grouped-window-list@cinnamon.org/2.json"
rm -f "$GWL_CFG"
cat > "$GWL_CFG" << 'GWL_EOF'
@json2@
GWL_EOF
