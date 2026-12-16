# vm-unit-failure: the shared failure record (lib/unit-failure.nix), driven
# through real system and user units that call the helper exactly as the
# production modules do. Invariants:
#
#   system unit exits non-zero  → /var/lib/unit-failures/<unit>.json, root-owned
#                                 0644 in a 0755 dir, this run's invocation id,
#                                 the helper's summary, no temp file left
#   SuccessExitStatus           → record left as it was (proves nothing)
#   stopped while activating    → recorded (systemd fails the oneshot with
#                                 result=signal, as OnFailure= saw it too)
#   system unit exits 0         → record cleared
#   system record written       → the user session toasts it once, not again
#                                 on a later directory change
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
          ExecStart = "/etc/uf-probe";
          SuccessExitStatus = [ 75 ];
          ExecStopPost = [ (unitFailure.system { summary = "Probe failed; likely: the test told it to."; }) ];
        };
      };

      systemd.user.services.uf-user-probe = {
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "/etc/uf-probe";
          ProtectHome = "tmpfs";
          ExecStopPost = [
            (unitFailure.user {
              summary = "User probe failed.";
              inspect = "journalctl --user -u uf-user-probe.service";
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
        return m.succeed(
            as_user("journalctl --user -u unit-failure-toast.service --no-pager") + " || true"
        ).count("unit-failure: toast uf-probe.service")

    def wait_toasts(n):
        # Path-triggered, so asynchronous to the failing unit.
        m.wait_until_succeeds(
            as_user("journalctl --user -u unit-failure-toast.service --no-pager")
            + f" | grep -c 'unit-failure: toast uf-probe.service' | grep -qx {n}",
            timeout=60,
        )

    m.wait_for_unit("multi-user.target")
    m.wait_for_unit("default.target", "jonathan")
    m.wait_until_succeeds(as_user("systemctl --user is-active unit-failure-toast.path"))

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

    # The user session raises the toast once for that record.
    wait_toasts(1)

    # ── system: a skip (SuccessExitStatus) leaves it ──
    probe("exit 75")
    m.succeed("systemctl start uf-probe.service")
    assert json.loads(m.succeed(f"cat {record}"))["invocation_id"] == invocation

    probe("exec sleep 600")
    m.succeed("systemctl start --no-block uf-probe.service")
    m.wait_until_succeeds("systemctl show -P ActiveState uf-probe.service | grep -qx activating")
    m.succeed("systemctl stop uf-probe.service")
    rec = json.loads(m.succeed(f"cat {record}"))
    assert rec["result"] == "signal" and rec["invocation_id"] != invocation, rec
    wait_toasts(2)

    # The directory changed again (no new record): no further toast.
    m.succeed("touch /var/lib/unit-failures/.unrelated && rm /var/lib/unit-failures/.unrelated")
    m.sleep(3)
    assert toasts() == 2, toasts()

    # ── system: the next clean run clears it ──
    probe("exit 0")
    m.succeed("systemctl start uf-probe.service")
    m.fail(f"test -e {record}")

    # A new failure is a new record, and a new toast.
    probe("exit 2")
    m.fail("systemctl start uf-probe.service")
    m.succeed(f"test -e {record}")
    wait_toasts(3)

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
