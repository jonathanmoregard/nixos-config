# vm-camera-relay: a v4l2-relayd producer survives a consumer attaching.
#
# With v4l2loopback's default of 2 write buffers per device, v4l2sink's pool has
# no headroom: once a consumer holds buffers, videoconvert's next allocation
# fails, the relay exits 0 and systemd restart-loops it. The fix is
# modules/nixos/v4l2loopback-buffers.nix, imported below as production does.
# No camera is needed: videotestsrc stands in for icamerasrc, and a consumer
# attaches the way Chrome does. Red without that module, green with it.
#
# Run: nix build .#checks.x86_64-linux.vm-camera-relay -L
{ pkgs, inputs }:
(import ./lib/common.nix { inherit pkgs inputs; }).mkMinimalTest {
  name = "vm-camera-relay";
  extraModules = [
    ../modules/nixos/v4l2loopback-buffers.nix
    ({ config, pkgs, ... }: {
      services.v4l2-relayd.instances.test = {
        enable = true;
        cardLabel = "Test Relay Camera";
        input.pipeline = "videotestsrc";
        # NV12, as the production ipu6ep instance: the mismatch with the YUY2
        # output makes the module insert `videoconvert ! queue`, and videoconvert
        # is what allocates from v4l2sink's pool. With YUY2 in, v4l2sink copies
        # and blocks on DQBUF instead of failing, and the lane falsely passes.
        input.format = "NV12";
      };
      environment.systemPackages = [ pkgs.v4l-utils ];
    })
  ];
  testScript = ''
    workstation.wait_for_unit("multi-user.target")
    workstation.wait_for_unit("v4l2-relayd-test.service")

    dev = workstation.succeed("cat /run/v4l2-relayd-test/device").strip()
    print(f"[diag] loopback device: {dev}")

    # The loopback has exclusive caps (-x 1): capture formats appear only once
    # the producer's v4l2sink is streaming. Before that, v4l2-ctl exits 0
    # without streaming and the frame assertions would be hollow.
    workstation.wait_until_succeeds(
        f"v4l2-ctl -d {dev} --list-formats 2>&1 | grep -q YUYV", timeout=60
    )

    pid_before = workstation.succeed(
        "systemctl show -p MainPID --value v4l2-relayd-test.service"
    ).strip()
    # A baseline, not 0: a restart before the format gate passed must not fail
    # the lane. The assertions check the delta across consumer sessions.
    restarts_before = workstation.succeed(
        "systemctl show -p NRestarts --value v4l2-relayd-test.service"
    ).strip()

    # Attach a consumer as a browser does, which switches the producer to
    # consumer-paced recycling; 90 frames at 30 fps is well past the failure
    # point, about 2 frames in. timeout bounds the hang when the producer dies
    # and the consumer's DQBUF blocks.
    consumer = workstation.execute(
        f"timeout 30 v4l2-ctl -d {dev} --stream-mmap --stream-count=90 "
        "--stream-to=/dev/null 2>&1"
    )
    print(f"[diag] consumer rc={consumer[0]} out={consumer[1]!r}")

    # Diagnostics before assertions: once one fails the VM is gone.
    print("[diag] relay journal:\n" + workstation.succeed(
        "journalctl -u v4l2-relayd-test.service --no-pager | tail -40"
    ))
    restarts = workstation.succeed(
        "systemctl show -p NRestarts --value v4l2-relayd-test.service"
    ).strip()
    pid_after = workstation.succeed(
        "systemctl show -p MainPID --value v4l2-relayd-test.service"
    ).strip()
    print(f"[diag] NRestarts={restarts} pid_before={pid_before} pid_after={pid_after}")

    # 1. The consumer must actually receive its 90 frames. v4l2-ctl
    #    prints one '<' marker per dequeued frame; rc alone is not
    #    enough (v4l2-ctl exits 0 on "unsupported stream type").
    frames = consumer[1].count("<")
    assert consumer[0] == 0, (
        f"consumer failed to stream 90 frames (rc={consumer[0]}): {consumer[1]!r}"
    )
    assert frames >= 90, (
        f"consumer dequeued only {frames}/90 frames — producer starved or died "
        f"mid-stream: {consumer[1]!r}"
    )
    # 2. The producer survives the attach: no restart, same PID.
    assert restarts == restarts_before, (
        f"v4l2-relayd-test restarted ({restarts_before} -> {restarts}) during "
        "a consumer attach — v4l2sink buffer-pool starvation (v4l2loopback "
        "write-buffer headroom)"
    )
    assert pid_before == pid_after, (
        f"relay main PID changed {pid_before} -> {pid_after} during consumer attach"
    )

    # 3. A second consumer session works too (rejoining a call): a wedge can
    #    appear only on the second open or after a detach.
    consumer2 = workstation.execute(
        f"timeout 30 v4l2-ctl -d {dev} --stream-mmap --stream-count=30 "
        "--stream-to=/dev/null 2>&1"
    )
    frames2 = consumer2[1].count("<")
    assert consumer2[0] == 0 and frames2 >= 30, (
        f"second consumer session broken (rc={consumer2[0]}, "
        f"frames={frames2}/30): {consumer2[1]!r}"
    )
    restarts2 = workstation.succeed(
        "systemctl show -p NRestarts --value v4l2-relayd-test.service"
    ).strip()
    assert restarts2 == restarts_before, (
        f"relay restarted ({restarts_before} -> {restarts2}) on second "
        "consumer session"
    )
  '';
}
