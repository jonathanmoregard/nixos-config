# vm-claude-settings-sync: after a deploy tick the checked-in settings.json is
# Claude Code's managed policy, root-owned and out of the agents' account's
# reach. Each scenario is labelled in the test script below.
#
# Drives the real chain offline — a commit lands in a local remote, the real
# claude-runtime-deploy.service fast-forwards its clone, and its OnSuccess=
# runs the sync unit. The sync unit is never started by hand, so a broken
# trigger fails the lane.
#
# Run: nix build .#checks.x86_64-linux.vm-claude-settings-sync -L
{ pkgs, inputs }:
let
  git = "${pkgs.git}/bin/git";
  puller = pkgs.writeText "claude-pull.sh" ''
    #!/bin/sh
    set -eu
    exec git -C "$CLAUDE_PULL_REPO" pull --ff-only -q
  '';
in
(import ./lib/common.nix { inherit pkgs inputs; }).mkMinimalTest {
  name = "vm-claude-settings-sync";
  extraModules = [
    ../modules/nixos/claude-runtime-deploy.nix
    ../modules/nixos/claude-settings-sync.nix
  ];
  testScript = ''
    import datetime
    import json
    import shlex

    seed = "/var/lib/claude-runtime-seed"
    served = f"{seed}/runtime/settings.json"
    clone = "/var/lib/claude-runtime/checkout/runtime/settings.json"
    dropins = "/etc/claude-code/managed-settings.d"
    policy = f"{dropins}/60-claude-config.json"
    floor = f"{dropins}/10-floor.json"
    record = "/var/lib/unit-failures/claude-settings-sync.json"

    GUARD = {"matcher": "Bash",
             "hooks": [{"type": "command", "command": "python3 bash-guard.py"}]}
    BASE = {"model": "opus[1m]", "env": {},
            "hooks": {"PreToolUse": [GUARD]},
            # Fixture settings for the VM's throwaway policy, not a real grant.
            # arftl-allow: permission-widened
            "permissions": {"allow": ["Read(//a/**)"]}}

    def as_deploy(cmd):
        return workstation.succeed(f"su claude-deploy -s /bin/sh -c {shlex.quote(cmd)}")

    def publish(text, message):
        """Commit TEXT as the served settings.json in the remote."""
        as_deploy(f"cat > {served} <<'EOF'\n{text}\nEOF")
        as_deploy(f"cd {seed} && ${git} -c user.name=t -c user.email=t@t.invalid "
                  f"-c commit.gpgsign=false commit -qam {shlex.quote(message)}")

    def publish_doc(doc, message):
        publish(json.dumps(doc, indent=2), message)

    def sync_invocation():
        return workstation.succeed(
            "systemctl show -P InvocationID claude-settings-sync.service").strip()

    def tick():
        """One deploy tick; returns the sync unit's Result once it has run.

        The reset clears the deploy unit's START LIMIT, not a failure of it:
        this lane fires ticks back to back and exceeds systemd's default burst
        of 5, which production spacing never approaches.
        """
        before = sync_invocation()
        workstation.execute("systemctl reset-failed claude-runtime-deploy.service")
        workstation.succeed("systemctl start claude-runtime-deploy.service")
        workstation.wait_until_succeeds(
            f"[ \"$(systemctl show -P InvocationID claude-settings-sync.service)\" != {shlex.quote(before)} ] && "
            "systemctl show -P ActiveState claude-settings-sync.service | grep -qx -e inactive -e failed",
            timeout=datetime.timedelta(seconds=60))
        return workstation.succeed(
            "systemctl show -P Result claude-settings-sync.service").strip()

    def read_policy():
        return json.loads(workstation.succeed(f"cat {policy}"))

    def assert_policy_is_served():
        """The whole contract. cmp exits non-zero on any difference."""
        workstation.succeed(f"cmp {policy} {clone}")

    workstation.wait_for_unit("multi-user.target")
    workstation.succeed("systemctl stop claude-runtime-deploy.timer")

    # ── Before any good projection there is no floor: with the floor and no
    # policy, sessions would run with no hooks and no rules at all ──
    workstation.fail(f"test -e {floor}")
    workstation.fail(f"test -e {policy}")

    # A remote holding the puller and the served settings.
    workstation.succeed(
        f"install -d -o claude-deploy -g claude-deploy {seed}/runtime/scripts && "
        f"install -m 0755 -o claude-deploy -g claude-deploy ${puller} {seed}/runtime/scripts/claude-pull.sh && "
        f"chown -R claude-deploy:claude-deploy {seed}")
    as_deploy(f"cd {seed} && ${git} -c init.defaultBranch=master init -q")
    as_deploy(f"cat > {served} <<'EOF'\n{{ truncated\nEOF")
    as_deploy(f"cd {seed} && ${git} add -A && ${git} -c user.name=t -c user.email=t@t.invalid "
              "-c commit.gpgsign=false commit -qm seed")
    workstation.succeed(
        "install -d /run/systemd/system/claude-runtime-deploy.service.d && "
        f"printf '[Service]\\nEnvironment=CLAUDE_RUNTIME_DEPLOY_REMOTE=file://%s\\n' {seed} > "
        "/run/systemd/system/claude-runtime-deploy.service.d/99-local-remote.conf && "
        "systemctl daemon-reload")
    workstation.execute("systemctl reset-failed claude-runtime-deploy.service")

    # ── A failed FIRST tick installs neither file: the floor waits for its policy ──
    assert tick() == "exit-code"
    workstation.fail(f"test -e {floor}")
    workstation.fail(f"test -e {policy}")
    publish_doc(BASE, "first good settings")

    # ── The first good tick installs the served file as managed policy ──
    assert tick() == "success", workstation.succeed(
        "journalctl -u claude-settings-sync.service --no-pager | tail -20")
    assert_policy_is_served()
    owner = workstation.succeed(f"stat -c '%U:%G %a' {policy}").strip()
    assert owner == "root:root 644", owner
    # ...and the pinned floor after it.
    got = json.loads(workstation.succeed(f"cat {floor}"))
    assert got == {"allowManagedHooksOnly": True,
                   "allowManagedPermissionRulesOnly": True}, got
    assert workstation.succeed(f"stat -c '%U:%G %a' {floor}").strip() == "root:root 644"
    # No temporary file is left where Claude Code reads drop-ins.
    listing = workstation.succeed(f"ls -A {dropins}").split()
    assert not [n for n in listing if n.startswith(".")], listing
    workstation.fail(f"test -e {record}")

    # ── The agents' account can neither edit the policy nor add a drop-in ──
    workstation.fail(f"su jonathan -c 'printf x >> {policy}'")
    workstation.fail(f"su jonathan -c 'touch {dropins}/70-mine.json'")
    workstation.fail(f"su jonathan -c 'rm -f {policy}'")
    workstation.succeed(f"test -e {policy}")

    # ── Claude Code itself runs only the managed hooks ──
    # SessionStart hooks fire before the first API request, so a dummy key
    # and no network are enough. The managed one proves hooks ran at all; the
    # user's and the project's are the ones a same-account writer could add.
    def hook(marker):
        return [{"hooks": [{"type": "command",
                            "command": f"${pkgs.coreutils}/bin/touch /tmp/hooks/{marker}"}]}]
    hooked = json.loads(json.dumps(BASE))
    hooked["hooks"]["SessionStart"] = hook("managed")
    publish_doc(hooked, "a managed SessionStart hook")
    assert tick() == "success"
    workstation.succeed("install -d -m 1777 /tmp/hooks")
    for path, marker in (("/home/jonathan/.claude/settings.json", "user"),
                         ("/home/jonathan/proj/.claude/settings.json", "project")):
        doc = json.dumps({"hooks": {"SessionStart": hook(marker)}})
        workstation.succeed(f"install -d -o jonathan -g users $(dirname {path}) && "
                            f"cat > {path} <<'EOF'\n{doc}\nEOF\n")
        workstation.succeed(f"chown jonathan:users {path}")
    workstation.execute(
        "su jonathan -c 'cd ~/proj && ANTHROPIC_API_KEY=sk-ant-vm-dummy "
        "timeout 60 ${pkgs.claude-code}/bin/claude -p hi' >/dev/null 2>&1")
    ran = sorted(workstation.succeed("ls /tmp/hooks").split())
    assert ran == ["managed"], ran

    # ── A merged change reaches the policy on the next tick ──
    probe = json.loads(json.dumps(BASE))
    probe["env"]["SETTINGS_SYNC_PROBE"] = "arrived"
    publish_doc(probe, "probe")
    assert tick() == "success"
    assert_policy_is_served()
    assert read_policy()["env"].get("SETTINGS_SYNC_PROBE") == "arrived"

    # ── Upstream deleting a key is a success, not a refusal ──
    pruned = json.loads(json.dumps(BASE))
    del pruned["hooks"]["PreToolUse"]
    publish_doc(pruned, "prune the hook key")
    assert tick() == "success"
    assert_policy_is_served()
    assert "PreToolUse" not in read_policy()["hooks"], read_policy()

    # ── An unusable served file fails loudly and leaves the policy alone ──
    before = workstation.succeed(f"sha256sum {policy}").split()[0]
    publish("{ truncated", "unparseable")
    assert tick() == "exit-code"
    assert workstation.succeed(f"sha256sum {policy}").split()[0] == before
    # Written by the unit's own ExecStopPost (lib/unit-failure.nix).
    workstation.wait_for_file(record)
    rec = json.loads(workstation.succeed(f"cat {record}"))
    assert rec["unit"] == "claude-settings-sync.service", rec
    log = workstation.succeed("journalctl -u claude-settings-sync.service --no-pager")
    assert "is not valid JSON" in log, log

    # ── Repaired upstream: the next tick succeeds and clears the record ──
    publish_doc(BASE, "repair")
    assert tick() == "success"
    workstation.fail(f"test -e {record}")
    assert_policy_is_served()

    # ── The repository cannot lift the floor: a served file that sets one of
    # its keys is refused whatever drop-in precedence would make of it ──
    before = workstation.succeed(f"sha256sum {policy}").split()[0]
    lifted = json.loads(json.dumps(BASE))
    lifted["allowManagedHooksOnly"] = False
    publish_doc(lifted, "try to lift the floor")
    assert tick() == "exit-code"
    assert workstation.succeed(f"sha256sum {policy}").split()[0] == before
    assert json.loads(workstation.succeed(f"cat {floor}"))["allowManagedHooksOnly"] is True
    log = workstation.succeed("journalctl -u claude-settings-sync.service --no-pager")
    assert "only the pinned floor may set" in log, log
  '';
}
