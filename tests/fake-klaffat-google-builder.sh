set -eu
test "$#" -eq 1
if [ "$1" = @localGoogleFixture@ ] \
    && [ -e /tmp/klaffat-hold-build ]; then
  printf 'entered\n' > /tmp/klaffat-build-entered
  while [ -e /tmp/klaffat-hold-build ]; do
    sleep 0.1
  done
fi
exit 0
