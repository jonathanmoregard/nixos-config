: "${CAPTURE_DIR:?CAPTURE_DIR must be set by the harness}"
[ "$#" -eq 1 ] || { echo "relay takes exactly one header argument, got $#" >&2; exit 2; }
printf '%s\n' "$1" > "$CAPTURE_DIR/header"
cat > "$CAPTURE_DIR/stdin"
