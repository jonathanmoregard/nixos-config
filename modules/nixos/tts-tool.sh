if [ -r "@path@" ]; then
  export FISH_AUDIO_API_KEY_FILE="@path@"
fi
# The auphonic CLI reads AUPHONIC_API_KEY only from env; reading the secret here
# keeps it in this process's env, not the user's shell.
if [ -r "@path2@" ]; then
  AUPHONIC_API_KEY="$(< "@path2@")"
  export AUPHONIC_API_KEY
fi
exec tts-tool "$@"
