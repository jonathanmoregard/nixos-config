# Not a VM lane: the host units of the egress-broker switchover
# (modules/nixos/research-broker.nix, research-vm-roll.nix), evaluated with
# a fake research-agent pin that ships a broker, and checked without
# booting anything. Seconds.
#
#   broker key rotation: every broker credential's encrypted store file is
#     a restart trigger of research-broker.service, so a rotation changes
#     the unit; the unit stays reloadIfChanged, so the switch reloads it
#     and the broker hands over to a successor started with the new keys.
#   drained roll (roll-harness.sh, roll-next.sh, sharing roll-lib.sh): the
#     generated research-vm-roll script and research-vm-install (the
#     install-microvm script) run against a private file tree with
#     systemctl/curl/ssh stubbed. The installer stages a switch's runner as
#     `next`, seeds `current` only when it names no bootable runner, and
#     arms the retry timer when `next` changed. The roll reads `next` once
#     with every slot held, checks it, makes it `current` and restarts once
#     (try-restart); a runner staged during the restart is rolled by the
#     next pass, at most 3 a run, then a deferral. An operator's stop at
#     any point stays a stop; a start that failed for good releases every
#     slot and the marker at once and exits 1 (the watchdog recovers it);
#     past readyTimeoutSeconds unready the same; either give-up arms the
#     retry, so a runner a switch staged meanwhile is still rolled. A VM
#     that runs no guest (failed, or between two of Restart='s attempts)
#     takes a staged runner as `current` without a start, after the same
#     order check: a revert of a runner that cannot start lands. The marker exists only
#     while a live roll holds the roll lock: a roll stopped mid-mark
#     removes it, the ExecStopPost backstop spares a live roll's. A scraper
#     whose /health is unreachable or malformed for the whole quiet cap
#     (never busy) is rolled anyway; a busy one defers; a slot a run holds
#     past slotWaitSeconds makes the roll give every slot back and defer.
#     The research VM rolls only onto code the scraper already runs
#     (checked before the drain and against the runner it promotes, with
#     every slot held, fail closed), and every scraper roll run that ends
#     starts the research roll. The drain probes first: with a slot busy
#     the roll holds none while it waits for it (calls keep the others),
#     then keeps it and takes the rest; one slotWaitSeconds bounds both
#     waits; a kill or deferral gives every slot back; and the roll drains
#     against a slot-only server cycling short runs. Two rolls started
#     together take the roll lock in turn: the second holds no slot until
#     the first releases, and defers past slotWaitSeconds. A roll right
#     after another lets the calls queued behind the first take their slots
#     before it drains; a readiness probe whose ssh hangs is bounded; and
#     both watchdogs check for the roll again where they queue a restart.
#     The research VM's installer seeds `current` only onto the code the
#     scraper's `current` mounts; a stopped VM whose `current` names no
#     bootable runner gets the staged one approved after the order check
#     (and started, when its last start was refused for want of one); every
#     roll run pins what `current` mounts; a give-up waits out the whole
#     readiness ceiling; the scraper's watchdog restarts a scraper whose
#     /health is down; the scraper kicks the research roll only after its
#     own.
#   G3 (g3-harness.sh): the installed research-mcp-protocheck refuses
#     while either microVM's booted code is not its current code, or its
#     runner state is missing or unreadable; it finds a legacy dial in a
#     logrotate rotation (.1, .9) of server.log, and reads the log where
#     research-agent writes it by default ($XDG_STATE_HOME, else
#     ~/.local/state). It refuses the two VMs on different code, any of
#     the six runner links moved during the check, and a live MCP process
#     whose wrapper label names another log, or none.
#
# vm-egress-switchover replays the switchover end to end; this check holds
# the parts that lane cannot reach (a key rotation) or reaches only slowly.
{ nixpkgs, pkgs }:
let
  inherit (nixpkgs) lib;

  credentials = [
    "exa-api-key"
    "tavily-api-key"
    "euipo-client-id"
    "euipo-client-secret"
    "ebay-client-id"
    "ebay-client-secret"
    "tradera-app-id"
    "tradera-app-key"
  ];

  # A pin that ships broker/ and scraper/; only its paths are read.
  fakeSrc = pkgs.runCommand "research-agent-fake-src" { } ''
    mkdir -p $out/broker $out/scraper
    touch $out/broker/server.py $out/scraper/server.py
  '';

  # agenix-rekey, reduced to the two attributes the modules read. `gen`
  # stands for the rekeyed ciphertext: agenix-rekey names a secret's store
  # file by a hash of it, so a rotation is a new file name.
  ageStub = gens: { lib, ... }: {
    options.age.secrets = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
        options.path = lib.mkOption {
          type = lib.types.str;
          default = "/run/agenix/${name}";
        };
        options.file = lib.mkOption {
          type = lib.types.str;
          default = builtins.toFile "${gens.${name} or "g0"}-${name}.age" "${name} ${gens.${name} or "g0"}";
        };
      }));
      default = { };
    };
    config.age.secrets = lib.genAttrs (credentials ++ [ "research-agent-host-key" ]) (_: { });
  };

  # research-vm-roll.nix sets microvm.vms.<vm>.restartIfChanged and reads
  # each guest's declared runner and toplevel (the installer's arguments).
  microvmStub = { lib, ... }: {
    options.microvm.vms = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
        options.restartIfChanged = lib.mkOption { type = lib.types.bool; default = true; };
        options.config = lib.mkOption {
          type = lib.types.raw;
          default.config = {
            microvm.declaredRunner = "/nix/store/00000000000000000000000000000000-microvm-${name}-runner";
            system.build.toplevel = "/nix/store/00000000000000000000000000000000-nixos-system-${name}";
          };
        };
      }));
      default = { };
    };
  };

  host = gens: (lib.nixosSystem {
    modules = [
      ../../modules/nixos/research-broker.nix
      ../../modules/nixos/research-vm-roll.nix
      (ageStub gens)
      microvmStub
      {
        nixpkgs.pkgs = pkgs.extend (_: _: {
          research-agent-mcp = { src = fakeSrc; hasBroker = true; slots = 2; };
        });
        system.stateVersion = "25.05";
        boot.loader.grub.enable = false;
        fileSystems."/" = { device = "none"; fsType = "tmpfs"; };
      }
    ];
  }).config;

  base = host { };
  rotated = host { tradera-app-key = "g1"; };

  brokerOf = c: c.systemd.services.research-broker;
  unitOf = c: c.systemd.units."research-broker.service".unit;

  expectedTriggers = map (n: base.age.secrets.${n}.file) credentials;

  # The roll script exactly as the unit runs it, and the two watchdogs'
  # scripts as their modules fill them.
  rollExec = base.systemd.services."research-vm-roll@".serviceConfig.ExecStart;
  roll = lib.removeSuffix " %i" rollExec;
  # The roll's ExecStopPost backstop, and install-microvm's script.
  backstop = lib.removeSuffix " %i" base.systemd.services."research-vm-roll@".serviceConfig.ExecStopPost;
  installCmd = base.systemd.services."install-microvm-research-agent".script;
  install = builtins.head (lib.splitString " " installCmd);
  # G3, the package the host installs.
  protocheck = lib.findFirst (p: (p.name or "") == "research-mcp-protocheck")
    (throw "research-mcp-protocheck is no longer in environment.systemPackages")
    base.environment.systemPackages;
  healthcheck = pkgs.writeText "research-agent-healthcheck.sh"
    (import ../../lib/script.nix ../../modules/nixos/research-agent-healthcheck.sh {
      keyscanTypes = "ed25519";
    });
  scraperHealthcheck = pkgs.writeText "scraper-healthcheck.sh"
    (import ../../lib/script.nix ../../modules/nixos/scraper-healthcheck.sh {
      keyscanTypes = "ed25519";
    });
in
assert lib.assertMsg (roll != rollExec && lib.hasSuffix "/bin/research-vm-roll" roll)
  "research-vm-roll@'s ExecStart is no longer `<script> %i`: ${rollExec}";
assert lib.assertMsg (installCmd == "${install} research-agent ${base.microvm.vms.research-agent.config.config.microvm.declaredRunner} ${base.microvm.vms.research-agent.config.config.system.build.toplevel}"
    && lib.hasSuffix "/bin/research-vm-install" install)
  "install-microvm-research-agent's script is no longer `research-vm-install <vm> <declaredRunner> <toplevel>`: ${installCmd}";
assert lib.assertMsg (let u = base.systemd.services."install-microvm-research-agent"; in
    lib.elem "install-microvm-scraper.service" u.after && lib.elem "install-microvm-scraper.service" u.wants)
  "install-microvm-research-agent must run after (and pull in) install-microvm-scraper: its seed reads the scraper's `current`, and a first install that ran it first would leave the research VM with no runner";
assert lib.assertMsg ((brokerOf base).reloadIfChanged)
  "research-broker.service must stay reloadIfChanged: a restart is the terminal stop, a reload the handover";
assert lib.assertMsg ((brokerOf base).restartTriggers == expectedTriggers) ''
  research-broker.service's restartTriggers must be exactly every broker
  credential's age.secrets.<name>.file, or a rotated key never reaches the
  running broker. Got: ${builtins.toJSON (brokerOf base).restartTriggers}'';
assert lib.assertMsg ("${unitOf base}" != "${unitOf rotated}")
  "rotating tradera-app-key left research-broker.service unchanged: the switch would never reload the broker";
assert lib.assertMsg ("${unitOf base}" == "${unitOf (host { })}")
  "research-broker.service differs between two evaluations of the same keys: restartTriggers is not deterministic";
pkgs.runCommand "research-egress-units"
{
  unit = "${unitOf base}/research-broker.service";
  rotatedUnit = "${unitOf rotated}/research-broker.service";
  expected = lib.concatStringsSep "\n" expectedTriggers;
  rotatedFile = rotated.age.secrets.tradera-app-key.file;
  inherit roll install backstop healthcheck scraperHealthcheck protocheck;
  rollLib = ./roll-lib.sh;
  moveLink = ./g3-move-link.py;
  fakeMcp = ./fake-research-agent-mcp-bootstrap.py;
  # jq: the scraper watchdog reads /health's status as the roll does.
  nativeBuildInputs = with pkgs; [ bash coreutils util-linux gnused gnugrep procps jq ];
} ''
  fail() { echo "FAIL: $*"; exit 1; }
  # The rendered unit, as the switch reads it.
  grep -qx 'X-ReloadIfChanged=true' "$unit" || fail "unit lacks X-ReloadIfChanged=true"
  trig=$(sed -n 's/^X-Restart-Triggers=//p' "$unit")
  [ -n "$trig" ] && [ -f "$trig" ] || fail "unit has no X-Restart-Triggers file"
  while IFS= read -r f; do
    grep -qF "$f" "$trig" || fail "X-Restart-Triggers lacks $f"
  done <<<"$expected"
  rtrig=$(sed -n 's/^X-Restart-Triggers=//p' "$rotatedUnit")
  grep -qF "$rotatedFile" "$rtrig" || fail "rotated unit's X-Restart-Triggers lacks the new file"
  # Rotation changes only the triggers: same ExecStart, same credentials.
  diff <(grep -v '^X-Restart-Triggers=' "$unit") <(grep -v '^X-Restart-Triggers=' "$rotatedUnit") \
    || fail "a rotation changed more of the unit than its triggers"
  for n in ${lib.concatStringsSep " " credentials}; do
    grep -q "^LoadCredential=$n:/run/agenix/$n\$" "$unit" || fail "unit does not load credential $n"
  done
  echo "broker key-rotation triggers: ok"
  bash ${./roll-harness.sh}
  bash ${./roll-next.sh}
  bash ${./g3-harness.sh}
  touch $out
''
