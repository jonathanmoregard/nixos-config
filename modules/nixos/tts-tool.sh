if [ -r "@path@" ]; then
  export FISH_AUDIO_API_KEY_FILE="@path@"
fi
# auphonic CLI reads AUPHONIC_API_KEY from env (no _FILE
# indirection support). Read the agenix secret here so it lives
# only in this process's env, not the user's shell.
if [ -r "@path2@" ]; then
  AUPHONIC_API_KEY="$(< "@path2@")"
  export AUPHONIC_API_KEY
fi
exec tts-tool "$@"
