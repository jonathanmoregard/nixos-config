{ pkgs, ... }:
# Host-level Android tooling for dellan: the intender-app project's vendored
# ./gradlew and docker-android emulator expect adb, a JDK and an SDK under
# ANDROID_HOME from the system. Versions follow the AGP settings in its
# infra/emulator/workspace/src/app/build.gradle.kts.
#
# No programs.adb: systemd-udev applies the uaccess rules, so the package
# suffices.
#
# The SDK needs `config.android_sdk.accept_license = true` in the nixpkgs
# import, set in flake.nix next to allowUnfree.
let
  # composeAndroidPackages defaults cmdline-tools to "latest"; this pins it.
  androidComposition = pkgs.androidenv.composeAndroidPackages {
    platformVersions = [ "34" ];
    buildToolsVersions = [ "34.0.0" ];
    cmdLineToolsVersion = "11.0";
    includeEmulator = false;       # intender-app uses docker-android
    includeSystemImages = false;   # likewise
    includeNDK = false;            # not used by intender-app
  };
  # `libexec/android-sdk` is androidenv's layout; tests/android-dev.nix catches a
  # move.
  androidSdkRoot = "${androidComposition.androidsdk}/libexec/android-sdk";
in
{
  environment.systemPackages = [
    pkgs.android-tools             # adb, fastboot
    androidComposition.androidsdk
  ];

  # Follows jvmTarget in intender-app's build.gradle.kts; bump together.
  # programs.java also sets JAVA_HOME, which gradle prefers over `java` on PATH.
  programs.java = {
    enable = true;
    package = pkgs.jdk17;
  };

  # AGP reads either, but some plugins (KSP, KAPT) respect only one.
  environment.sessionVariables = {
    ANDROID_HOME = androidSdkRoot;
    ANDROID_SDK_ROOT = androidSdkRoot;
  };
}
