if [ -r "@path@" ]; then
  export ANTHROPIC_API_KEY_FILE="@path@"
fi
exec prose-decorate "$@"
