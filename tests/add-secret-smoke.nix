# add-secret-smoke — runtime-invocation harness for the add-secret
# wrapper (home/add-secret.nix; the exact derivation the primary host puts on
# PATH is asserted below via deployedBin, not a rebuilt copy).
#
# What this exercises (fast — cheap runCommand, seconds):
#   - name validation rejects invalid shapes (uppercase, leading digit)
#   - preflight refuses when not in a nixos-config worktree root
#   - refuses when the secret is already declared in the target file
#   - interactive prompt mode displays both prompts and completes under a PTY
#   - happy path (TEST_MODE=1):
#       - writes secrets/<name>.age (valid age file — starts with the
#         `age-encryption.org/v1` header)
#       - inserts age.secrets.<name> block above the marker in
#         profiles/workstation/default.nix when the host file (dellan)
#         has no marker
#       - refuses to overwrite an existing .age file on rerun
#   - a host file that carries its own marker (example-server) is the
#     target instead; no marker anywhere refuses without leaving a .age
#   - --from-clipboard on X11 (real Xvfb + xclip owner), including the
#     fallback when WAYLAND_DISPLAY is set but unusable; the stored value
#     is decrypted and compared. No session at all refuses clearly.
#     The working-Wayland branch needs a compositor and is not covered.
#
# What is NOT exercised here (requires real nix eval / real gh / real
# rekey — must be manually tested on the workstation; see the PR body):
#   - `nix eval` sanity check
#   - `agenix-rekey rekey`
#   - git commit / push / gh pr create
#
# Run: nix build .#checks.x86_64-linux.add-secret-smoke -L
{ pkgs, addSecretPkg, deployedBin }:

pkgs.runCommand "add-secret-smoke"
  {
    inherit deployedBin;
    tool = "${addSecretPkg}/bin/add-secret";
    nativeBuildInputs = with pkgs; [ bash coreutils git gnugrep gnused age openssh util-linux xorg-server xclip ];
  } (builtins.readFile ./add-secret-smoke.sh)
