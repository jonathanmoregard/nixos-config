# vm-coderabbit-broker: the CodeRabbit nudge broker as a socket service.
#
# Boots modules/nixos/coderabbit-broker with a fixture key
# (tests/lib/coderabbit-key-fixture.nix) and a loopback fake of CodeRabbit's
# REST API (tests/lib/fake-coderabbit-api.py), then drives it the way Claude
# Code does: as jonathan, through the store-path relay that the MCP
# registration runs. Invariants:
#
#   the key file             owned by `coderabbit`, 0400; jonathan cannot read it
#   the broker's state       owned by `coderabbit`; jonathan cannot write it,
#                            so an agent cannot reset the rate limit
#   the socket               root:coderabbit-broker-clients 0660; another
#                            local user cannot connect
#   one request per head     the first request_review returns 202 with the
#                            key sent to the API; a second, over a new
#                            connection (a new service instance), reads
#                            CodeRabbit's status (review in progress) and is
#                            refused without reaching the review endpoint
#
# The request-handling gates themselves are the coderabbit-broker unit
# check's (tests/coderabbit-broker/test_broker.py).
#
# Run: nix build .#checks.x86_64-linux.vm-coderabbit-broker -L
{ pkgs, inputs }:
let
  fixture = import ./lib/coderabbit-key-fixture.nix { inherit pkgs; };
  relay = import ../modules/nixos/coderabbit-broker/relay.nix { inherit pkgs; };
  port = 8789;
  log = "/var/lib/fake-coderabbit/requests.jsonl";
  mcp = method: params: builtins.toJSON ({ jsonrpc = "2.0"; id = 1; inherit method; }
    // pkgs.lib.optionalAttrs (params != null) { inherit params; });
  requestLines = pkgs.writeText "coderabbit-broker-requests.jsonl" ''
    ${mcp "initialize" { }}
    ${mcp "tools/call" { name = "request_review"; arguments = { repo = "jonathanmoregard/claude-config"; pr = 7; }; }}
  '';
in
(import ./lib/common.nix { inherit pkgs inputs; }).mkMinimalTest {
  name = "vm-coderabbit-broker";
  extraModules = [
    ../modules/nixos/coderabbit-broker
    {
      age.identityPaths = [ "${fixture}/identity" ];
      services.coderabbitBroker = {
        enable = true;
        keyCiphertext = "${fixture}/coderabbit-broker-key.age";
        apiUrl = "http://127.0.0.1:${toString port}";
      };
      systemd.services.fake-coderabbit = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${pkgs.python3}/bin/python3 ${./lib/fake-coderabbit-api.py} ${toString port} ${fixture}/key.txt ${log}";
          StateDirectory = "fake-coderabbit";
        };
      };
    }
  ];
  testScript = ''
    import json

    key = "/run/agenix/coderabbit-broker-key"
    sock = "/run/coderabbit-broker/mcp.sock"
    state = "/var/lib/coderabbit-broker"

    workstation.wait_for_unit("multi-user.target")
    workstation.wait_for_unit("coderabbit-broker.socket")
    workstation.wait_for_unit("fake-coderabbit.service")
    workstation.wait_for_open_port(${toString port})

    with subtest("only the coderabbit user can read the key"):
        assert workstation.succeed(f"stat -L -c '%U %a' {key}").strip() == "coderabbit 400"
        workstation.succeed(f"runuser -u coderabbit -- test -r {key}")
        workstation.fail(f"su - jonathan -c 'cat {key}'")

    with subtest("the socket admits the client group only"):
        assert workstation.succeed(f"stat -c '%U %G %a' {sock}").strip() == "root coderabbit-broker-clients 660"
        workstation.fail(f"runuser -u nobody -- ${pkgs.socat}/bin/socat -t 5 - UNIX-CONNECT:{sock} < /dev/null")

    def nudge():
        out = workstation.succeed(
            "su - jonathan -c '(cat ${requestLines}; sleep 5) | ${relay}/bin/coderabbit-broker-mcp'"
        )
        replies = [json.loads(line) for line in out.splitlines() if line.strip()]
        assert replies[0]["result"]["serverInfo"]["name"] == "coderabbit-broker", replies
        return replies[1]["result"]

    def requests():
        text = workstation.succeed("cat ${log} || true")
        return [json.loads(line) for line in text.splitlines() if line.strip()]

    with subtest("first request for the head is accepted, with the key sent"):
        first = nudge()
        assert not first.get("isError"), first
        reply = json.loads(first["content"][0]["text"])
        assert reply["status"] == 202 and reply["accepted"] is True, reply
        posts = [r for r in requests() if r["method"] == "POST"]
        assert len(posts) == 1 and posts[0]["key_ok"], posts
        assert all(r["user_agent"] == "coderabbit-broker/1.0.0" for r in requests()), requests()

    with subtest("a second request for the same head is refused before the review endpoint"):
        second = nudge()
        assert second.get("isError"), second
        assert "in progress (reviewing)" in second["content"][0]["text"], second
        assert len([r for r in requests() if r["path"].endswith("/review")
                    and r["method"] == "GET"]) == 2, requests()
        assert len([r for r in requests() if r["method"] == "POST"]) == 1, requests()

    with subtest("jonathan cannot reset the broker's state"):
        assert workstation.succeed(f"stat -c '%U %a' {state}").strip() == "coderabbit 700"
        workstation.fail(f"su - jonathan -c 'rm -f {state}/state.json'")
        workstation.fail(f"su - jonathan -c 'ls {state}'")
  '';
}
