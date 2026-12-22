# vm-sandbox-seccomp: srt's Unix-socket filter is real, not declared.
#
# `allowAllUnixSockets = false` needs the helper `apply-seccomp`, which
# nixpkgs' sandbox-runtime ships without: srt then logs one debug line and
# runs unfiltered. overlays/sandbox-runtime.nix builds it. The package builds
# either way, so this lane checks behaviour, in two halves:
#   FILTER  apply-seccomp, run directly, denies socket(AF_UNIX).
#   WIRING  srt finds that binary and says it applies the filter.
# WIRING reads srt's debug log instead of probing through srt: apply-seccomp
# nests a user namespace inside bwrap's, which this VM refuses, so a probe
# fails in every arm; the arms assert on log content, not exit status. A VM,
# not a runCommand, because a GitHub Actions runner refuses even the
# un-nested namespace.
#
# Run: nix build .#checks.x86_64-linux.vm-sandbox-seccomp -L
{ pkgs, inputs }:
let
  applySeccomp =
    "${pkgs.sandbox-runtime}/lib/node_modules/@anthropic-ai/sandbox-runtime"
    + "/vendor/seccomp/x64/apply-seccomp";

  # The same package without overlays/sandbox-runtime.nix: the negative
  # control for WIRING, so a log line srt prints regardless cannot pass.
  unpatched = inputs.nixpkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system}.sandbox-runtime;

  probe = pkgs.writeText "af-unix-probe.py" ''
    import socket
    import sys

    try:
        socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    except OSError as exc:
        print(f"blocked: {exc}")
        sys.exit(3)
    print("allowed")
  '';

  # Deny-all egress, one writable temp dir, blocking ON. Shared by both WIRING
  # arms so the only difference between them is which package's srt reads it.
  srtSettings = pkgs.writeText "srt-settings.json" (builtins.toJSON {
    filesystem = {
      denyRead = [ ];
      allowWrite = [ "/tmp" ];
      denyWrite = [ ];
    };
    network = {
      allowedDomains = [ ];
      deniedDomains = [ "*" ];
      allowAllUnixSockets = false;
    };
  });

  # PLACEHOLDER arms: how srt holds a protected file that does not exist yet
  # (.gitmodules in a flake repo without submodules). allowAllUnixSockets
  # keeps apply-seccomp, and the nested user namespace this VM refuses, out
  # of the way, so the command really runs.
  shortRepo = "/home/jonathan/flake";
  # .gitmodules there is past the 108-byte limit of a unix socket path.
  longRepo = "/home/jonathan/${pkgs.lib.strings.replicate 100 "l"}/flake";
  placeholderSettings = repo: pkgs.writeText "srt-placeholder.json" (builtins.toJSON {
    filesystem = {
      denyRead = [ ];
      allowWrite = [ repo probeCache ];
      denyWrite = [ ];
    };
    network = {
      allowedDomains = [ ];
      deniedDomains = [ ];
      allowAllUnixSockets = true;
    };
  });
  # nix's fetcher cache, writable as the jobs broker gives a job its own.
  probeCache = "/home/jonathan/.cache/srt-probe";
  placeholderProbe = pkgs.writeShellScript "placeholder-probe" (import ../lib/script.nix ./placeholder-probe.sh {
    probeCache = probeCache;
  });
in
(import ./lib/common.nix { inherit pkgs inputs; }).mkMinimalTest {
  name = "vm-sandbox-seccomp";
  extraModules = [
    {
      # srt's own runtime dependencies (it builds a bwrap command line and
      # proxies through socat); without them it fails before the seccomp stage.
      environment.systemPackages = [
        pkgs.sandbox-runtime
        pkgs.python3
        pkgs.bubblewrap
        pkgs.socat
        pkgs.git
        pkgs.ripgrep
      ];
      nix.settings.experimental-features = [ "nix-command" "flakes" ];
    }
  ];
  testScript = ''
    import shlex

    workstation.wait_for_unit("multi-user.target")

    # The helper has to be at exactly this path. srt probes it and nothing
    # else before falling back to a global npm install that does not exist
    # here, so a move is as good as a removal.
    workstation.succeed("test -x ${applySeccomp}")

    # --- FILTER: the helper's filter is real -----------------------------
    #
    # Control. Without it the filtered arm proves nothing: a probe that
    # cannot run at all also fails to open a socket.
    bare = workstation.succeed("${pkgs.python3}/bin/python3 ${probe}").strip()
    assert bare == "allowed", bare

    rc, out = workstation.execute(
        "${applySeccomp} ${pkgs.python3}/bin/python3 ${probe} 2>&1"
    )
    out = out.strip()
    # Distinguish the filter working from the sandbox failing to start. Only
    # the probe's own `blocked:` line means socket(AF_UNIX, ...) was denied;
    # anything else is apply-seccomp failing before the filter applied, and
    # that must fail the lane rather than read as protection.
    assert out.startswith("blocked:"), (rc, out)
    assert rc == 3, (rc, out)

    # --- WIRING: srt resolves that same helper ---------------------------
    #
    # Negative control FIRST, so a mistake that makes both arms vacuous shows
    # up here. Un-overlaid nixpkgs srt must report the fail-open state, in the
    # words the real incident was found by.
    _, unpatched_log = workstation.execute(
        "${unpatched}/bin/srt -d -s ${srtSettings} -c true 2>&1"
    )
    assert "apply-seccomp binary not found in any expected location" in unpatched_log, (
        "un-overlaid sandbox-runtime did NOT report a missing apply-seccomp, so "
        "the assertion below cannot distinguish a resolved helper from an "
        f"unresolved one:\n{unpatched_log}"
    )
    assert "unix socket blocking disabled" in unpatched_log, unpatched_log

    # The assertion. Overlaid srt must resolve the helper at the path the
    # overlay installs it to, and say it is applying the filter. An overlay
    # that stops producing the binary, or installs it a directory over, lands
    # back in the negative control's log above and fails here.
    _, log = workstation.execute(
        "${pkgs.sandbox-runtime}/bin/srt -d -s ${srtSettings} -c true 2>&1"
    )
    assert "Found apply-seccomp binary: ${applySeccomp}" in log, log
    assert "Applying seccomp filter for Unix socket blocking" in log, log
    assert "unix socket blocking disabled" not in log, log

    # --- PLACEHOLDER: an absent protected file reads empty and stays absent
    def as_jonathan(cmd):
        return workstation.succeed(f"su jonathan -c {shlex.quote(cmd)}")

    def host_nix(repo):
        as_jonathan(f"cd {repo} && nix flake metadata --no-write-lock-file . >/dev/null")

    def start(name, srt, repo, settings):
        as_jonathan(
            f"cd {repo} && setsid {srt} -s {settings} -- ${placeholderProbe} "
            f"/home/jonathan/{name}.release >/home/jonathan/{name}.log 2>&1 </dev/null "
            f"& echo $! >/home/jonathan/{name}.pid")
        workstation.wait_until_succeeds(f"grep -q READY /home/jonathan/{name}.log", timeout=180)
        return workstation.succeed(f"cat /home/jonathan/{name}.log")

    def finish(name):
        as_jonathan(f"touch /home/jonathan/{name}.release")
        workstation.wait_until_fails(f"kill -0 $(cat /home/jonathan/{name}.pid)", timeout=60)

    as_jonathan("mkdir -p ${probeCache}")
    for repo in ("${shortRepo}", "${longRepo}"):
        as_jonathan(
            f"mkdir -p {repo} && cd {repo} && git init -q"
            " && echo '{ outputs = _: { }; }' > flake.nix && git add flake.nix"
            " && git -c user.name=t -c user.email=t@t.invalid commit -qm init")

    # Negative control: nixpkgs' srt binds /dev/null on a nodev mount, which
    # nix cannot open inside, so the arms below can tell the fix from no fix.
    log = start("upstream", "${unpatched}/bin/srt", "${shortRepo}",
                "${placeholderSettings shortRepo}")
    finish("upstream")
    assert "nix=failed" in log and "parsing .gitmodules" in log, log

    for name, repo, settings in (
        ("short", "${shortRepo}", "${placeholderSettings shortRepo}"),
        ("long", "${longRepo}", "${placeholderSettings longRepo}"),
    ):
        log = start(name, "${pkgs.sandbox-runtime}/bin/srt", repo, settings)
        assert "read=0" in log, log
        assert "create=blocked" in log, log
        assert "write=ok" in log, log
        assert "nix=ok" in log, log
        # The owner's nix in the same repo while the sandbox holds it.
        workstation.succeed(f"test -f {repo}/.gitmodules && test ! -s {repo}/.gitmodules")
        host_nix(repo)
        finish(name)
        workstation.succeed(f"test ! -e {repo}/.gitmodules")
        assert as_jonathan(f"git -C {repo} status --porcelain") == "", name

    # srt killed before its cleanup runs: whatever it leaves must not break
    # the owner's nix there, now or under the next sandbox.
    start("killed", "${pkgs.sandbox-runtime}/bin/srt", "${shortRepo}",
          "${placeholderSettings shortRepo}")
    workstation.succeed("kill -KILL $(cat /home/jonathan/killed.pid)")
    finish("killed")
    workstation.succeed("f=${shortRepo}/.gitmodules; test ! -e $f || { test -f $f && test ! -s $f; }")
    host_nix("${shortRepo}")
    log = start("after-kill", "${pkgs.sandbox-runtime}/bin/srt", "${shortRepo}",
                "${placeholderSettings shortRepo}")
    assert "read=0" in log and "create=blocked" in log and "write=ok" in log and "nix=ok" in log, log
    host_nix("${shortRepo}")
    finish("after-kill")
  '';
}
