export FASTDETECT_COMPLETIONS_URL="https://api.fireworks.ai/inference/v1/completions"
export FASTDETECT_MODEL="accounts/fireworks/models/gpt-oss-20b"
if [ -r "@path@" ]; then
  DEEPINFRA_API_KEY="$(< "@path@")"
  export DEEPINFRA_API_KEY
fi
if [ -r "@path2@" ]; then
  HF_TOKEN="$(< "@path2@")"
  export HF_TOKEN
fi
exec python3 "$HOME/.claude/skills/brand-copy/neural_channel.py" "$@"
