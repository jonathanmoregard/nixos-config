if [ $# -lt 2 ]; then
  echo "usage: feature-vm-screencap <qmp-sock> <output.png>" >&2
  exit 2
fi
sock="$1"
out="$2"
if [ ! -S "$sock" ]; then
  echo "[feature-vm-screencap] no QMP socket at $sock — is the VM running?" >&2
  exit 1
fi
# QEMU writes the screendump to a path it can access.
# Drop it next to the socket so the path is already
# under the launcher's run dir.
ppm="$(dirname "$sock")/screenshot.ppm"
rm -f "$ppm"
{
  printf '{"execute":"qmp_capabilities"}\n'
  printf '{"execute":"screendump","arguments":{"filename":"%s"}}\n' "$ppm"
  # Give QEMU time to render + write before EOF closes the socket.
  sleep 2
} | socat -t 10 - UNIX-CONNECT:"$sock" >/dev/null
if [ ! -s "$ppm" ]; then
  echo "[feature-vm-screencap] screendump produced no PPM output" >&2
  exit 1
fi
pnmtopng "$ppm" > "$out"
rm -f "$ppm"
echo "$out"
