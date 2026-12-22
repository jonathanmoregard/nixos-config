# offline-ai-smoke: runtime harness for the weekly smoke test
# (scripts/offline-ai-smoke.py, wrapped in modules/nixos/offline-ai.nix). No
# VM, no model: every program the script calls is a fake on PATH that
# records its argv and behaves as the environment tells it. The cases are in
# offline-ai-smoke-harness.sh.
#
# Run: nix build .#checks.x86_64-linux.offline-ai-smoke -L
{ pkgs, smoke }:
let
  fakeOfflineAi = pkgs.writeShellScript "offline-ai" (builtins.readFile ./offline-ai.sh);
  # Idle time in ms: the n-th call returns the n-th word of FAKE_IDLE_SEQ, the
  # last word repeats. Default: an hour idle.
  fakeXprintidle = pkgs.writeShellScript "xprintidle" (builtins.readFile ./xprintidle.sh);
  fakeNotify = pkgs.writeShellScript "notify-send" ''
    echo "notify-send $*" >> "$FAKE_LOG"
  '';
  # The n-th call exits with the n-th word of FAKE_LOCK_SEQ (75 = another job holds
  # the memory lock), the last word repeats; 0 runs the command. Default: lock free.
  fakeMemoryRun = pkgs.writeShellScript "nix-memory-run" (builtins.readFile ./nix-memory-run.sh);
  # `systemctl --user is-active -- <unit>`: active (rc 0) for the units named in
  # FAKE_ACTIVE_UNITS, otherwise inactive (rc 3), or a broken systemd that
  # cannot be asked (FAKE_UNIT_STATE=broken).
  fakeSystemctl = pkgs.writeShellScript "systemctl" (builtins.readFile ./systemctl.sh);
in
pkgs.runCommand "offline-ai-smoke-harness"
  {
    nativeBuildInputs = [ pkgs.python3 pkgs.coreutils pkgs.jq pkgs.gnugrep ];
  } (import ../lib/script.nix ./offline-ai-smoke-harness.sh {
    smoke = smoke;
    fakeOfflineAi = fakeOfflineAi;
    fakeXprintidle = fakeXprintidle;
    fakeNotify = fakeNotify;
    fakeMemoryRun = fakeMemoryRun;
    fakeSystemctl = fakeSystemctl;
  })
