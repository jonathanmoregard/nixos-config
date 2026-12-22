{ config, pkgs, ... }:
{
  hardware.cpu.amd.updateMicrocode = true;
  hardware.enableRedistributableFirmware = true;

  # Radeon 890M uses upstream amdgpu + Mesa. Do not force other kernel parameters
  # before suspend and GPU stress have been measured on the real machine.
  hardware.graphics = {
    enable = true;
    enable32Bit = true;
  };

  # amdgpu's custom brightness curve overflows on this panel: near-maximum
  # brightness (and the boot default, 65535) wraps actual_brightness to 0, a
  # black screen. 0x40000 = DC_DISABLE_CUSTOM_BRIGHTNESS_CURVE (linear mapping).
  # Drop it once max brightness reads back non-zero without it on the pinned
  # kernel.
  boot.kernelParams = [ "amdgpu.dcdebugmask=0x40000" ];

  # Motorcomm YT6801 Ethernet (eno1) has no in-tree driver; nixpkgs packages
  # Motorcomm's out-of-tree one.
  boot.extraModulePackages = [ config.boot.kernelPackages.yt6801 ];

  # Upstream driver provides Fn keys, keyboard controls, and charging policy.
  # Tailor stays disabled until its Gen10 support is hardware-tested.
  hardware.tuxedo-drivers = {
    enable = true;
    settings.charging-profile = "stationary";
  };

  # AMD platform/EPP integration is the conservative baseline. Dellan's
  # Intel-specific TLP policy lives in dell-latitude-7440.nix.
  services.power-profiles-daemon.enable = true;
  services.tlp.enable = false;
  services.thermald.enable = false;

  # Hardware diagnostics, plus a local dictation candidate.
  environment.systemPackages = with pkgs; [
    libva-utils
    lm_sensors
    vulkan-tools
    whisper-cpp-vulkan
  ];
}
