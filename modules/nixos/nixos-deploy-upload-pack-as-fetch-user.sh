exec @util_linux@/bin/setpriv \
  --reuid=@fetchUser@ --regid=@fetchUser@ --clear-groups \
  --no-new-privs --inh-caps=-all --bounding-set=-all --reset-env \
  @coreutils@/bin/env GIT_CONFIG_GLOBAL=/dev/null GIT_PROTOCOL="${GIT_PROTOCOL:-}" \
  @git@/bin/git-upload-pack --strict --timeout=60 @stagingRepo@
