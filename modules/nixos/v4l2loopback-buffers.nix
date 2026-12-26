# v4l2loopback write-buffer headroom for the camera relay. With the default 2
# buffers, a consumer (Chrome, Meet) that holds buffers leaves GStreamer
# v4l2sink's pool none to spare: videoconvert's next allocation fails and
# v4l2-relayd silently exits 0; the camera shows a second of video, then
# "camera not found". 8 buffers survive attach/detach, ~11 MB extra per device.
#
# A module parameter applies at module load, so the running system keeps the
# old value until reboot (or: stop v4l2-relayd-ipu6, delete the device, reload
# v4l2loopback, start the relay). Guarded by tests/camera-relay.nix.
{ ... }:
{
  # Merges with the v4l2-relayd module's own
  # "options v4l2loopback devices=0" line — modprobe.d(5) combines
  # multiple `options` lines for the same module.
  boot.extraModprobeConfig = ''
    options v4l2loopback max_buffers=8
  '';
}
