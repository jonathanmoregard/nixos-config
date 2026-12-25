set -eu
export HOME=$TMPDIR
for bin in @wrappers@; do
  reply=$(python3 -I @smoke_py@ "$bin")
  echo "$bin: $reply"
done
touch "$out"
