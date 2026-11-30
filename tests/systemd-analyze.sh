unit=${*: -1}
score=$(awk -v u="$unit" '$1 == u { print $2 }' "$FAKE_DIR/scores")
[ -n "$score" ] || { echo "Unit $unit not found." >&2; exit 1; }
echo "  NAME   DESCRIPTION   EXPOSURE"
echo "→ Overall exposure level for $unit: $score UNSAFE 😨"
