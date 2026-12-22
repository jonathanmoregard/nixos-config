{ pkgs, ... }:
{
  imports = [
    # The camera relay dies without write-buffer headroom on the loopback device.
    ./v4l2loopback-buffers.nix
  ];

  hardware.cpu.intel.updateMicrocode = true;

  # Iris Xe graphics + VA-API video acceleration (Raptor Lake → iHD driver)
  hardware.graphics = {
    enable = true;
    enable32Bit = true;
    extraPackages = with pkgs; [
      intel-media-driver
      vpl-gpu-rt
    ];
  };
  environment.sessionVariables.LIBVA_DRIVER_NAME = "iHD";

  # Battery / power management. TLP > power-profiles-daemon for aggressive saving.
  services.power-profiles-daemon.enable = false;
  services.tlp = {
    enable = true;
    settings = {
      # intel_pstate offers only performance and powersave, and performance pins
      # idle cores at full clock. powersave plus EPP hints is the intended idiom.
      CPU_SCALING_GOVERNOR_ON_AC = "powersave";
      CPU_SCALING_GOVERNOR_ON_BAT = "powersave";
      CPU_ENERGY_PERF_POLICY_ON_AC = "balance_performance";
      CPU_ENERGY_PERF_POLICY_ON_BAT = "power";
      START_CHARGE_THRESH_BAT0 = 75;
      STOP_CHARGE_THRESH_BAT0 = 85;
    };
  };

  services.thermald.enable = true;

  # Intel IPU6 MIPI webcam (ipu6ep on Raptor Lake). Without it the OV02C10 sensor
  # enumerates but nothing produces frames; plain-v4l2 apps use the relay's
  # loopback at /dev/video50.
  hardware.ipu6 = {
    enable = true;
    platform = "ipu6ep";
  };

  # Upstream's ipu6 module starts v4l2-relayd without waiting for the sensor
  # stack. Unlimited restarts with a 5s backoff keep a slow cold boot out of
  # start-limit-hit. The relay negotiates caps only once something opens the
  # device fully, and Chrome's soft open gets no frames, so ExecStartPost grabs
  # one frame first. It retries while the relay comes up; `-` keeps a failed
  # prime from failing the relay.
  systemd.services.v4l2-relayd-ipu6 = {
    # HAL logs through syslog(3): on stdout glibc full-buffers them and they reach
    # the journal minutes late, and the watchdog greps them. logSink
    # (STDOUT|SYSLOG|FILELOG) is undocumented, taken from the HAL's CameraLog.cpp.
    environment.logSink = "SYSLOG";
    unitConfig.StartLimitBurst = 0;
    serviceConfig.RestartSec = "5s";
    serviceConfig.ExecStartPost = [
      "-${pkgs.writeShellApplication {
        name = "v4l2-relayd-ipu6-prime";
        runtimeInputs = [ pkgs.v4l-utils pkgs.coreutils ];
        text = builtins.readFile ./v4l2-relayd-ipu6-prime.sh;
      }}/bin/v4l2-relayd-ipu6-prime"
    ];
  };

  # IPU6 camera self-heal watchdog. The OV02C10 sensor sometimes stops delivering
  # frames; the HAL then logs `CamHAL[WAR] <id0>@waitFrame, time out happens,
  # wait recovery` every ~5s and never recovers, while getUserMedia still
  # succeeds on a black frame. Restarting the relay rebuilds the producer against
  # the attached consumer, as opening Cheese does. The watchdog greps the relay
  # journal for that line and for a run of "Scheduled restart job" lines (a crash
  # loop) and restarts the relay. Passive, so an idle camera stays off.
  #
  # Never an active frame probe: a second reader gets EBUSY while Chrome holds the
  # stream, and older v4l2loopback can destroy that stream. Never touch the PCI
  # bus: rebinding IPU6 corrupts IVSC/CSE state into a reboot-only wedge.
  systemd.tmpfiles.rules = [
    "d /run/ipu6-camera-watchdog 0700 root root -"
    # Notify flag lives in a world-readable dir so the user-session path
    # unit can inotify-watch it (the 0700 state dir above is root-only).
    "d /run/ipu6-camera-notify 0755 root root -"
  ];

  systemd.services.ipu6-camera-watchdog = {
    description = "Detect IPU6 waitFrame wedge and self-heal (mimics opening Cheese)";
    # oneshot + timer, not a journalctl -f follower, which keeps the state machine
    # simple.
    serviceConfig = {
      Type = "oneshot";
      User = "root"; # `systemctl restart` of the relay needs root
      # Recovery restarts with --no-block, so a tick takes seconds. A tick killed
      # mid-recovery would strand an incremented burst counter, so the script stays
      # short rather than the timeout long.
      TimeoutStartSec = "30s";
    };
    path = [ pkgs.systemd pkgs.coreutils pkgs.gnugrep ];
    # makeJobScript runs this under `bash -e`. Script comments must not contain the
    # strings the vm-base PCI-guard greps reject.
    script = builtins.readFile ./ipu6-camera-watchdog.sh;
  };

  systemd.timers.ipu6-camera-watchdog = {
    description = "Periodic IPU6 camera waitFrame-wedge probe";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # Boot delay past the relay's cold-boot settling (a few auto-
      # restarts are normal there and must not trip the thrash signal).
      OnBootSec = "90s";
      # Detection within ~15-30s with syslog delivery; with bursty stdout, within the
      # flush interval.
      OnUnitActiveSec = "15s";
      # Don't replay missed ticks all at once after suspend/resume.
      Persistent = false;
      Unit = "ipu6-camera-watchdog.service";
    };
  };

  # Give-up latch notification: the root watchdog writes the flag, this user unit
  # runs notify-send. PathChanged, not PathExists, so a persisting flag does not
  # retrigger.
  systemd.user.paths.ipu6-camera-watchdog-notify = {
    wantedBy = [ "default.target" ];
    pathConfig.PathChanged = "/run/ipu6-camera-notify/wedged";
  };
  systemd.user.services.ipu6-camera-watchdog-notify = {
    description = "Desktop notification: IPU6 camera could not self-heal";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "ipu6-camera-watchdog-notify" ''
        ${pkgs.libnotify}/bin/notify-send -u critical "Camera wedged" \
          "The webcam stopped delivering frames and could not self-heal after repeated tries. A reboot will fix it. (Inspect: journalctl -u v4l2-relayd-ipu6.service)"
      '';
    };
  };

}
