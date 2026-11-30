# Local Klaffat development server with real Google (and optionally
# Microsoft) Calendar OAuth.
#
# The user-facing launcher never reads OAuth credentials. Root decrypts the
# existing agenix-compatible ciphertext during ExecStartPre, extracts only the
# Google client pair, and systemd gives those values to a dedicated service
# account. See docs/superpowers/specs/2026-09-12-klaffat-local-google-capability-design.md.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.klaffatLocalGoogle;
  serviceName = "klaffat-local-google";
  serviceUser = serviceName;
  runtimeDir = "/run/${serviceName}";
  preparedDir = "${runtimeDir}/prepared";
  stateDir = "/var/lib/${serviceName}";
  databaseName = serviceName;
  expectedBinary = "target/local-google/debug/klaffat";
  expectedStatic = "crates/klaffat-web/dist";
  expectedKek = "tests/e2e/fixtures/test-kek";
  endpointOverrideNames = [
    "KLAFFAT_GOOGLE_AUTH_URL_OVERRIDE"
    "KLAFFAT_GOOGLE_TOKEN_URL_OVERRIDE"
    "KLAFFAT_GOOGLE_JWKS_URL_OVERRIDE"
    "KLAFFAT_GOOGLE_FREEBUSY_URL_OVERRIDE"
    "KLAFFAT_GOOGLE_EVENTS_URL_OVERRIDE"
    "KLAFFAT_GOOGLE_REVOKE_URL_OVERRIDE"
    "KLAFFAT_MS_AUTH_URL_OVERRIDE"
    "KLAFFAT_MS_TOKEN_URL_OVERRIDE"
    "KLAFFAT_MS_JWKS_URL_OVERRIDE"
    "KLAFFAT_MS_EVENTS_URL_OVERRIDE"
    "KLAFFAT_MS_FREEBUSY_URL_OVERRIDE"
    "KLAFFAT_MS_CALENDAR_VIEW_URL_OVERRIDE"
  ];

  acceptedOriginPatterns = lib.concatStringsSep "|" (
    map lib.escapeShellArg cfg.acceptedOrigins
  );

  buildKlaffat = pkgs.writeShellApplication {
    name = "klaffat-local-google-build";
    runtimeInputs = [ pkgs.coreutils pkgs.nix ];
    text = builtins.readFile ./klaffat-local-google-build.sh;
  };

  # Each client id is public configuration and each client secret is not, so
  # they live in different places: the ids in the Klaffat repo's
  # public-config.json, the secrets alone inside the agenix bundle. This script
  # joins them back into the one environment file the server reads. An older
  # bundle may still carry an id; that is accepted while it agrees with the
  # repo, and refused when it does not, because a secret paired with the wrong
  # client is worth stopping for rather than guessing between two sources.
  #
  # Google is required. Microsoft is optional and keyed on public
  # configuration: while its public id is missing or a placeholder
  # ("demo-unused"), every Microsoft line in the bundle is ignored, whatever it
  # holds, so a bundle that predates this provider keeps working. Once a real
  # id is configured, the Microsoft lines get the same checks as Google's.
  extractGoogleEnvironment = pkgs.writeText "extract-klaffat-google-environment.py" ''
    import json
    import pathlib
    import re
    import sys

    providers = {
        "GOOGLE": ("googleClientId", True),
        "MS": ("microsoftClientId", False),
    }
    placeholder_ids = {"", "demo-unused"}
    allowed = {
        f"KLAFFAT_{prefix}_{part}"
        for prefix in providers
        for part in ("CLIENT_ID", "CLIENT_SECRET")
    }
    values = {}
    assignment = re.compile(r"^(?:export[ \t]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$")
    safe_value = re.compile(r"^[A-Za-z0-9._~+:/=-]+$")

    try:
        source = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
        public_config = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
        destination = pathlib.Path(sys.argv[3])
    except (OSError, UnicodeError, IndexError):
        raise SystemExit("OAuth environment could not be read")

    try:
        public_oauth = json.loads(public_config)["oauth"]
    except (ValueError, TypeError, KeyError):
        raise SystemExit("public configuration has no oauth section")
    if not isinstance(public_oauth, dict):
        raise SystemExit("public oauth configuration is not an object")

    for raw_line in source.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        match = assignment.fullmatch(line)
        if match is None or match.group(1) not in allowed:
            continue
        name, value = match.groups()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        values.setdefault(name, []).append(value)

    def bundled(name):
        found = values.get(name, [])
        if len(found) > 1:
            raise SystemExit(f"duplicate {name} assignment")
        if not found:
            return None
        value = found[0]
        if not value or safe_value.fullmatch(value) is None:
            raise SystemExit(f"invalid {name} assignment")
        return value

    output_values = {}
    for prefix, (public_key, required) in providers.items():
        id_name = f"KLAFFAT_{prefix}_CLIENT_ID"
        secret_name = f"KLAFFAT_{prefix}_CLIENT_SECRET"
        public_client_id = public_oauth.get(public_key)
        if isinstance(public_client_id, str):
            public_client_id = public_client_id.strip()
        configured = (
            isinstance(public_client_id, str)
            and public_client_id not in placeholder_ids
        )
        if not configured:
            if required:
                raise SystemExit(f"public {public_key} is missing or a placeholder")
            continue
        if safe_value.fullmatch(public_client_id) is None:
            raise SystemExit(f"invalid public {public_key}")
        secret = bundled(secret_name)
        if secret is None:
            if required:
                raise SystemExit(f"missing required {secret_name} assignment")
            # A configured provider without its secret stays off.
            continue
        bundled_client_id = bundled(id_name)
        if bundled_client_id is not None and bundled_client_id != public_client_id:
            raise SystemExit(f"bundled {id_name} contradicts public configuration")
        output_values[id_name] = public_client_id
        output_values[secret_name] = secret

    try:
        with destination.open("w", encoding="ascii", newline="\n") as output:
            for name in sorted(output_values):
                output.write(f"{name}={output_values[name]}\n")
    except OSError:
        raise SystemExit("OAuth environment could not be written")
  '';

  prepare = pkgs.writeShellApplication {
    name = "klaffat-local-google-prepare";
    runtimeInputs = [ pkgs.coreutils pkgs.findutils pkgs.python3 ];
    text = import ../../lib/script.nix ./klaffat-local-google-prepare.sh {
      google_env = lib.escapeShellArg "${runtimeDir}/google.env";
      selectionFile = lib.escapeShellArg cfg.selectionFile;
      worktreeRoot = lib.escapeShellArg cfg.worktreeRoot;
      expectedBinary = expectedBinary;
      expectedStatic = expectedStatic;
      expectedKek = expectedKek;
      encryptedEnvironmentRelativePath = cfg.encryptedEnvironmentRelativePath;
      publicConfigRelativePath = cfg.publicConfigRelativePath;
      operator = lib.escapeShellArg cfg.operator;
      operator2 = cfg.operator;
      identityFile = lib.escapeShellArg cfg.identityFile;
      preparedDir = lib.escapeShellArg preparedDir;
      preparedDir_klaffat = lib.escapeShellArg "${preparedDir}/klaffat";
      preparedDir_static = lib.escapeShellArg "${preparedDir}/static";
      preparedDir_kek = lib.escapeShellArg "${preparedDir}/kek";
      serviceUser = lib.escapeShellArg serviceUser;
      env_age = lib.escapeShellArg "${preparedDir}/klaffat-env.age";
      decrypted_XXXXXX = lib.escapeShellArg "${runtimeDir}/decrypted.XXXXXX";
      decryptTimeoutSeconds = toString cfg.decryptTimeoutSeconds;
      decryptProgram = lib.escapeShellArg cfg.decryptProgram;
      env_XXXXXX = lib.escapeShellArg "${runtimeDir}/google.env.XXXXXX";
      extractGoogleEnvironment = extractGoogleEnvironment;
      preparedDir_worktree = lib.escapeShellArg "${preparedDir}/source-worktree";
    };
  };

  runServer = pkgs.writeShellApplication {
    name = "klaffat-local-google-server";
    runtimeInputs = [ pkgs.coreutils ];
    text = import ../../lib/script.nix ./klaffat-local-google-server.sh {
      port = toString cfg.port;
      databaseName = databaseName;
      preparedDir = preparedDir;
      stateDir = stateDir;
      endpointOverrideNames = lib.concatStringsSep " " (map lib.escapeShellArg endpointOverrideNames);
    };
  };

  verifyListener = pkgs.writers.writePython3Bin "klaffat-local-google-verify-listener" { } ''
    import http.client
    import os
    import pathlib
    import socket
    import sys
    import time


    def fail(message: str) -> None:
        print(f"klaffat-local-google: {message}", file=sys.stderr)
        raise SystemExit(1)


    if len(sys.argv) != 4:
        fail("listener verifier expected a PID, port, and attempt count")

    try:
        main_pid = int(sys.argv[1])
        port = int(sys.argv[2])
        attempts = int(sys.argv[3])
    except ValueError:
        fail("listener verifier received an invalid argument")

    process = pathlib.Path(f"/proc/{main_pid}")
    expected_ipv4_address = f"0100007F:{port:04X}"
    packed_ipv6_loopback = socket.inet_pton(socket.AF_INET6, "::1")
    proc_ipv6_loopback = "".join(
        packed_ipv6_loopback[index:index + 4][::-1].hex()
        for index in range(0, len(packed_ipv6_loopback), 4)
    ).upper()
    expected_ipv6_address = f"{proc_ipv6_loopback}:{port:04X}"


    def listener_state() -> tuple[bool, bool]:
        try:
            sockets = {
                os.readlink(entry)
                for entry in (process / "fd").iterdir()
                if entry.is_symlink()
            }
            tcp4_rows = (process / "net/tcp").read_text(
                encoding="ascii"
            ).splitlines()[1:]
            tcp6_rows = (process / "net/tcp6").read_text(
                encoding="ascii"
            ).splitlines()[1:]
        except (FileNotFoundError, PermissionError, ProcessLookupError):
            return False, False

        owns_ipv4 = False
        for row in tcp4_rows:
            fields = row.split()
            if (
                len(fields) > 9
                and fields[1].upper() == expected_ipv4_address
                and fields[3] == "0A"
                and f"socket:[{fields[9]}]" in sockets
            ):
                owns_ipv4 = True

        foreign_ipv6 = False
        for row in tcp6_rows:
            fields = row.split()
            if (
                len(fields) > 9
                and fields[1].upper() == expected_ipv6_address
                and fields[3] == "0A"
                and f"socket:[{fields[9]}]" not in sockets
            ):
                foreign_ipv6 = True

        return owns_ipv4, foreign_ipv6


    last_health_error = "health endpoint never became reachable"
    for _attempt in range(attempts):
        if not process.exists():
            fail("server process exited before owning its listener")
        owns_ipv4, foreign_ipv6 = listener_state()
        if foreign_ipv6:
            fail("another process owns localhost's IPv6 listener")
        if owns_ipv4:
            connection = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
            try:
                connection.request("GET", "/healthz")
                response = connection.getresponse()
                response.read()
                if response.status == 200:
                    raise SystemExit(0)
                last_health_error = (
                    f"health endpoint returned HTTP {response.status}"
                )
            except OSError as error:
                last_health_error = f"health request failed: {error}"
            finally:
                connection.close()
        time.sleep(1)

    fail(
        "server process did not expose its own healthy IPv4 listener: "
        + last_health_error
    )
  '';

  launcher = pkgs.writeShellApplication {
    name = "klaffat-local-google";
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.git pkgs.systemd pkgs.util-linux ];
    text = import ../../lib/script.nix ./klaffat-local-google.sh {
      worktreeRoot = lib.escapeShellArg cfg.worktreeRoot;
      acceptedOriginPatterns = acceptedOriginPatterns;
      selectionFile = lib.escapeShellArg cfg.selectionFile;
      buildProgram = lib.escapeShellArg cfg.buildProgram;
      expectedBinary = expectedBinary;
      serviceName = serviceName;
      port = toString cfg.port;
    };
  };
in
{
  options.services.klaffatLocalGoogle = {
    enable = lib.mkEnableOption "the isolated local Klaffat server with real Google Calendar OAuth";

    operator = lib.mkOption {
      type = lib.types.str;
      default = "jonathan";
      description = "The local user allowed to select and operate the fixed service.";
    };

    worktreeRoot = lib.mkOption {
      type = lib.types.str;
      default = "/home/jonathan/worktrees";
      description = "Canonical parent of selectable klaffat-* development worktrees.";
    };

    selectionFile = lib.mkOption {
      type = lib.types.str;
      default = "/home/jonathan/.local/state/klaffat-local-google/worktree";
      description = "Operator-owned file containing the selected canonical worktree path.";
    };

    publicConfigRelativePath = lib.mkOption {
      type = lib.types.str;
      default = "deploy/klaffat-demo/public-config.json";
      description = ''
        Repo-relative path to Klaffat's public deployment configuration, which
        carries the Google client id. The id is not a secret and deliberately
        does not live in agenix; only the client secret does.
      '';
    };

    encryptedEnvironmentRelativePath = lib.mkOption {
      type = lib.types.str;
      default = "deploy/secrets/klaffat-env.age";
      description = "Fixed path, relative to the worktree, of the age-encrypted environment.";
    };

    acceptedOrigins = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "https://github.com/jonathanmoregard/klaffat.git"
        "git@github.com:jonathanmoregard/klaffat.git"
        "ssh://git@github.com/jonathanmoregard/klaffat.git"
        "https://github.com/klaffat/klaffat.git"
        "git@github.com:klaffat/klaffat.git"
        "ssh://git@github.com/klaffat/klaffat.git"
      ];
      description = "Repository origins accepted by the unprivileged build helper.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 3740;
      description = "Loopback port for the local real-Google development server.";
    };

    identityFile = lib.mkOption {
      type = lib.types.str;
      default = "/etc/ssh/ssh_host_ed25519_key";
      description = "Root-only age identity used to decrypt the Klaffat environment.";
    };

    decryptProgram = lib.mkOption {
      type = lib.types.str;
      default = "${pkgs.age}/bin/age";
      internal = true;
      description = "Age-compatible decryptor path; overridden only by the VM fixture.";
    };

    decryptTimeoutSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      internal = true;
      description = "Bound for the root decryption subprocess.";
    };

    buildProgram = lib.mkOption {
      type = lib.types.str;
      default = "${buildKlaffat}/bin/klaffat-local-google-build";
      internal = true;
      description = "Unprivileged Klaffat build helper; overridden only by the VM fixture.";
    };

    healthAttempts = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      internal = true;
      description = "One-second health attempts made by the launcher.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.hasPrefix "/" cfg.worktreeRoot;
        message = "services.klaffatLocalGoogle.worktreeRoot must be absolute";
      }
      {
        assertion = lib.hasPrefix "/" cfg.selectionFile;
        message = "services.klaffatLocalGoogle.selectionFile must be absolute";
      }
      {
        assertion = !(lib.hasPrefix "/" cfg.encryptedEnvironmentRelativePath)
          && !(lib.hasInfix ".." cfg.encryptedEnvironmentRelativePath);
        message = "services.klaffatLocalGoogle.encryptedEnvironmentRelativePath must be a traversal-free relative path";
      }
    ];

    users.groups.${serviceUser} = { };
    users.users.${serviceUser} = {
      isSystemUser = true;
      group = serviceUser;
      home = stateDir;
      createHome = false;
      shell = pkgs.shadow;
    };

    services.postgresql = {
      enable = true;
      settings.listen_addresses = lib.mkForce "";
      ensureDatabases = [ databaseName ];
      ensureUsers = [
        {
          name = serviceUser;
          ensureDBOwnership = true;
        }
      ];
    };

    environment.systemPackages = [ launcher ];
    security.polkit.enable = true;
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        var permittedVerbs = ["start", "stop", "restart", "reset-failed"];
        if (action.id == "org.freedesktop.systemd1.manage-units" &&
            subject.user == ${builtins.toJSON cfg.operator} &&
            action.lookup("unit") == "${serviceName}.service" &&
            permittedVerbs.indexOf(action.lookup("verb")) >= 0) {
          return polkit.Result.YES;
        }
      });
    '';

    systemd.services.${serviceName} = {
      description = "Local Klaffat with real Google Calendar OAuth";
      after = [ "postgresql.service" "postgresql-setup.service" ];
      requires = [ "postgresql.service" "postgresql-setup.service" ];
      environment = {
        BASE_URL = "http://localhost:${toString cfg.port}";
        DATABASE_URL = "postgresql:///${databaseName}?host=/run/postgresql";
        KLAFFAT_BIND = "127.0.0.1:${toString cfg.port}";
      };
      serviceConfig = {
        Type = "simple";
        User = serviceUser;
        Group = serviceUser;
        RuntimeDirectory = serviceName;
        RuntimeDirectoryMode = "0700";
        StateDirectory = serviceName;
        StateDirectoryMode = "0700";
        ExecStartPre = "+${prepare}/bin/klaffat-local-google-prepare";
        EnvironmentFile = "-${runtimeDir}/google.env";
        ExecStart = "${runServer}/bin/klaffat-local-google-server";
        ExecStartPost = "${verifyListener}/bin/klaffat-local-google-verify-listener $MAINPID ${toString cfg.port} ${toString cfg.healthAttempts}";
        # This is an explicitly operator-launched development service.
        # Automatic retries would repeat the root-only preparation and
        # decryption path after a malformed selector or ciphertext; the
        # launcher is the single deliberate restart path instead.
        Restart = "no";
        TimeoutStartSec = "120s";
        TimeoutStopSec = "30s";
        UMask = "0077";
        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = "read-only";
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectProc = "invisible";
        ProtectSystem = "strict";
        ProcSubset = "pid";
        RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        CapabilityBoundingSet = "";
        AmbientCapabilities = "";
        SystemCallArchitectures = "native";
      };
    };
  };
}
