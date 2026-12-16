# vm-unit-failure: the shared failure record (lib/unit-failure.nix), driven
# through real system and user units that call the helper exactly as the
# production modules do. Invariants:
#
#   system unit exits non-zero  → /var/lib/unit-failures/<unit>.json, root-owned
#                                 0644 in a 0755 dir, this run's invocation id,
#                                 the helper's summary, no temp file left
#   SuccessExitStatus,          → record left as it was (proves nothing)
#     ExecCondition skip
#   stopped or restarted        → record left as it was: systemd fails the
#     while activating (SIGTERM,  oneshot with result=signal, but a shutdown,
#     or trapped and exit 143)    logout or deploy restart is no verdict
#   exit 141, no stop requested → recorded (a pipefail SIGPIPE is a failure)
#   TimeoutStartSec kill        → recorded (result=timeout)
#   system unit exits 0         → record cleared
#   system record written       → the graphical session toasts it once, not
#                                 again on a later directory change, and not
#                                 lost when it lands before the session, while
#                                 the toaster is busy or down, or while no
#                                 notification daemon answers (retried).
#                                 Counted where the toast lands: a stand-in
#                                 daemon (unit-failure-notifyd.py) logs each.
#   user unit exits non-zero    → ~/.local/state/claude-unit-failures/<unit>.json,
#     (sandboxed home)            0600 in a 0700 dir, in the REAL home; offline
#                                 toast suppressed when the helper asks for it
#   user unit exits 0           → record cleared
#   failed record write         → no temp file, no record
#
# Run: nix build .#checks.x86_64-linux.vm-unit-failure -L
{ pkgs, inputs }:
let
  unitFailure = import ../lib/unit-failure.nix { inherit pkgs; };
  notifyd = pkgs.python3.withPackages (p: [ p.dbus-fast ]);
in
(import ./lib/common.nix { inherit pkgs inputs; }).mkMinimalTest {
  name = "vm-unit-failure";
  extraModules = [
    ../modules/nixos/unit-failures.nix
    {
      users.users.jonathan.linger = true;

      systemd.services.uf-probe = {
        serviceConfig = {
          Type = "oneshot";
          User = "jonathan";
          ExecCondition = "/bin/sh -c 'test ! -e /run/uf-skip'";
          ExecStart = "/etc/uf-probe";
          SuccessExitStatus = [ 75 ];
          ExecStopPost = [ (unitFailure.system { summary = "Probe failed; likely: the test told it to."; }) ];
        };
      };

      # What a desktop login does: pull in graphical-session.target, which
      # refuses a manual start (NixOS's fake-graphical-session pattern).
      systemd.user.targets.uf-session = {
        bindsTo = [ "graphical-session.target" ];
        before = [ "graphical-session.target" ];
      };
      systemd.user.services.uf-notifyd.serviceConfig = {
        Type = "dbus";
        BusName = "org.freedesktop.Notifications";
        ExecStart = "${notifyd}/bin/python3 ${./unit-failure-notifyd.py} /tmp/uf-toasts";
      };

      systemd.user.services.uf-user-probe = {
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "/etc/uf-probe";
          ProtectHome = "tmpfs";
          ExecStopPost = [
            (unitFailure.user {
              summary = "User probe failed.";
              quietOffline = true;
            })
          ];
        };
      };
    }
  ];
  testScript = ''
    import json

    m = workstation
    record = "/var/lib/unit-failures/uf-probe.json"
    user_record = "/home/jonathan/.local/state/claude-unit-failures/uf-user-probe.json"

    def probe(body):
        m.succeed(f"printf '#!/bin/sh\\n{body}\\n' > /etc/uf-probe && chmod 0755 /etc/uf-probe")

    def as_user(cmd):
        return f"su - jonathan -c 'XDG_RUNTIME_DIR=/run/user/$(id -u) {cmd}'"

    def toasts():
        return m.succeed("cat /tmp/uf-toasts 2>/dev/null || true").count("uf-probe.service FAILED")

    def wait_toasts(n):
        # Watcher-driven, so asynchronous to the failing unit.
        m.wait_until_succeeds(f"test \"$(grep -c 'uf-probe.service FAILED' /tmp/uf-toasts)\" = {n}", timeout=60)

    m.wait_for_unit("multi-user.target")
    m.wait_for_unit("default.target", "jonathan")

    # ── system: exit 141 with no stop requested (a pipefail SIGPIPE) is a
    #    failure, recorded at boot before any desktop session exists ──
    probe("exit 141")
    m.fail("systemctl start uf-probe.service")
    rec = json.loads(m.succeed(f"cat {record}"))
    assert rec["result"] == "exit-code" and rec["exit_status"] == "141", rec

    # ── the session appears with no notification daemon yet: the toast does
    #    not land and is retried until one answers, then lands once ──
    m.fail(as_user("systemctl --user is-active unit-failure-toast.service"))
    m.succeed(as_user("systemctl --user start uf-session.target"))
    m.wait_until_succeeds(
        as_user("journalctl --user -u unit-failure-toast.service --no-pager") + " | grep -q 'notify-send failed'"
    )
    assert toasts() == 0, toasts()
    m.succeed(as_user("systemctl --user start uf-notifyd.service"))
    wait_toasts(1)

    # ── system: a clean run records nothing ──
    probe("exit 0")
    m.succeed("systemctl start uf-probe.service")
    m.fail(f"test -e {record}")

    # ── system: a failing run records THIS run, root-owned, atomically ──
    probe("exit 1")
    m.fail("systemctl start uf-probe.service")
    invocation = m.succeed("systemctl show -P InvocationID uf-probe.service").strip()
    raw = m.succeed(f"su jonathan -s /bin/sh -c 'cat {record}'")
    print("[diag] system record: " + raw)
    rec = json.loads(raw)
    assert sorted(rec) == sorted(
        ["unit", "result", "exit_status", "invocation_id", "failed_at", "summary", "inspect"]
    ), rec
    assert rec["unit"] == "uf-probe.service", rec
    assert rec["result"] == "exit-code" and rec["exit_status"] == "1", rec
    assert rec["invocation_id"] == invocation, (rec, invocation)
    assert rec["summary"] == "Probe failed; likely: the test told it to.", rec
    assert rec["inspect"] == "journalctl -u uf-probe.service -n 100", rec
    assert rec["failed_at"].endswith("Z"), rec
    perms = m.succeed(f"stat -c '%U:%G %a' /var/lib/unit-failures {record}").split("\n")
    assert perms[:2] == ["root:root 755", "root:root 644"], perms
    m.fail(f"su jonathan -s /bin/sh -c 'echo x >> {record}'")
    m.succeed("test -z \"$(ls -A /var/lib/unit-failures | grep -v '^uf-probe.json$')\"")
    log = m.succeed("journalctl -u uf-probe.service --no-pager")
    assert "uf-probe.service FAILED (result=exit-code status=1)" in log, log

    # The session raises the toast once for that record.
    wait_toasts(2)

    # ── system: a skip (SuccessExitStatus) leaves it ──
    probe("exit 75")
    m.succeed("systemctl start uf-probe.service")
    assert json.loads(m.succeed(f"cat {record}"))["invocation_id"] == invocation

    # ── system: an ExecCondition skip leaves it ──
    m.succeed("touch /run/uf-skip")
    m.execute("systemctl start uf-probe.service")
    m.succeed("rm /run/uf-skip")
    print("[diag] skip: " + m.succeed("journalctl -u uf-probe.service --no-pager | tail -3"))
    assert json.loads(m.succeed(f"cat {record}"))["invocation_id"] == invocation

    # ── system: a stop mid-run (shutdown, logout, deploy restart) leaves it,
    #    whether the run dies of the SIGTERM or traps it and exits 143 ──
    for body in ["exec sleep 600", "trap \"exit 143\" TERM; sleep 600 & wait"]:
        probe(body)
        m.succeed("systemctl start --no-block uf-probe.service")
        # Running its body: the sleep exists only once any trap is set.
        m.wait_until_succeeds("pgrep -x sleep")
        m.succeed("systemctl stop uf-probe.service")
        print("[diag] stop: " + m.succeed("journalctl -u uf-probe.service --no-pager | tail -3"))
        assert json.loads(m.succeed(f"cat {record}"))["invocation_id"] == invocation, body

    # A deploy restarts the unit: the run the restart stops is no verdict either.
    probe("exec sleep 600")
    m.succeed("systemctl start --no-block uf-probe.service")
    m.wait_until_succeeds("pgrep -x sleep")
    first = m.succeed("systemctl show -P InvocationID uf-probe.service").strip()
    m.succeed("systemctl restart --no-block uf-probe.service")
    m.wait_until_succeeds(f"systemctl show -P InvocationID uf-probe.service | grep -vqx {first}")
    m.wait_until_succeeds("pgrep -x sleep")
    m.succeed("systemctl stop uf-probe.service")
    print("[diag] restart: " + m.succeed("journalctl -u uf-probe.service --no-pager | tail -6"))
    assert json.loads(m.succeed(f"cat {record}"))["invocation_id"] == invocation

    # ── system: a TimeoutStartSec kill is a failure ──
    m.succeed(
        "mkdir -p /run/systemd/system/uf-probe.service.d"
        " && printf '[Service]\\nTimeoutStartSec=2\\n' > /run/systemd/system/uf-probe.service.d/timeout.conf"
        " && systemctl daemon-reload"
    )
    probe("exec sleep 600")
    m.fail("systemctl start uf-probe.service")
    # arftl-allow: destructive-rm — inside the test VM; removes only the drop-in made just above.
    m.succeed("rm -r /run/systemd/system/uf-probe.service.d && systemctl daemon-reload")
    rec = json.loads(m.succeed(f"cat {record}"))
    assert rec["result"] == "timeout" and rec["invocation_id"] != invocation, rec
    wait_toasts(3)

    # The directory changed again (no new record): no further toast.
    m.succeed("touch /var/lib/unit-failures/.unrelated && rm /var/lib/unit-failures/.unrelated")
    m.sleep(3)
    assert toasts() == 3, toasts()

    # ── system: the next clean run clears it ──
    probe("exit 0")
    m.succeed("systemctl start uf-probe.service")
    m.fail(f"test -e {record}")

    # A new failure is a new record, and a new toast.
    probe("exit 2")
    m.fail("systemctl start uf-probe.service")
    m.succeed(f"test -e {record}")
    wait_toasts(4)

    # ── a record that lands while the toaster is busy is toasted too ──
    # A FIFO renamed in as a record holds the toaster in its read until the
    # test writes to the FIFO through its other name, which changes nothing
    # in the record directory.
    hold, held = "/var/lib/uf-hold", "/var/lib/unit-failures/zz-hold.json"
    m.succeed(f"mkfifo -m 0644 {hold} && ln {hold} {hold}.json && mv {hold}.json {held}")
    m.wait_until_succeeds("pgrep -u jonathan -f zz-hold", timeout=30)
    probe("exit 4")
    m.fail("systemctl start uf-probe.service")
    m.succeed(f"echo x > {hold}")
    wait_toasts(5)
    m.succeed(f"rm {held} && timeout 5 sh -c 'exec 3<>{hold}; echo x >&3; sleep 1'; rm {hold}")

    # ── the toaster's first scan: a record written while it was down toasts
    #    once when it starts; one already toasted does not toast again ──
    m.succeed(as_user("systemctl --user stop unit-failure-toast.service"))
    probe("exit 5")
    m.fail("systemctl start uf-probe.service")
    m.succeed(as_user("systemctl --user start unit-failure-toast.service"))
    wait_toasts(6)
    m.succeed(as_user("systemctl --user restart unit-failure-toast.service"))
    m.sleep(3)
    assert toasts() == 6, toasts()

    # ── a record write that fails leaves no temp file and no record ──
    m.succeed(f"rm -f {record}")
    recorder = m.succeed(
        "systemctl show -P ExecStopPost uf-probe.service | grep -o 'path=[^ ;]*' | cut -d= -f2"
    ).strip()
    spec = m.succeed(
        "systemctl show -P ExecStopPost uf-probe.service | grep -o '/nix/store/[^ ;]*-unit-failure-spec.json' | head -1"
    ).strip()
    m.fail(
        "bash -c 'ulimit -f 0; SERVICE_RESULT=exit-code EXIT_STATUS=1 "
        f"exec {recorder} record system uf-probe {spec}'"
    )
    m.succeed("test -z \"$(ls -A /var/lib/unit-failures)\"")

    # ── user: a sandboxed user unit records into the real home ──
    probe("exit 1")
    m.execute(as_user("systemctl --user start uf-user-probe.service"))
    raw = m.succeed(f"cat {user_record}")
    print("[diag] user record: " + raw)
    rec = json.loads(raw)
    assert rec["unit"] == "uf-user-probe.service" and rec["exit_status"] == "1", rec
    assert rec["summary"] == "User probe failed.", rec
    perms = m.succeed(
        f"stat -c '%U %a' /home/jonathan/.local/state/claude-unit-failures {user_record}"
    ).split("\n")
    assert perms[:2] == ["jonathan 700", "jonathan 600"], perms
    log = m.succeed(as_user("journalctl --user -u uf-user-probe.service --no-pager"))
    assert "network offline — desktop notification suppressed" in log, log

    probe("exit 0")
    m.succeed(as_user("systemctl --user start uf-user-probe.service"))
    m.fail(f"test -e {user_record}")
  '';
}
