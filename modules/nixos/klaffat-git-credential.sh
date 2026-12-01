if [ ! -r "@file@" ]; then
  echo "klaffat-git-credential: cannot read @file@ (services.klaffatInfra.remoteTokenFiles)" >&2
  exit 1
fi
token="$(@coreutils@/bin/cat @file2@)"
if [ -z "$token" ]; then
  echo "klaffat-git-credential: @file@ is empty" >&2
  exit 1
fi
printf 'username=x-access-token\npassword=%s\n' "$token"
