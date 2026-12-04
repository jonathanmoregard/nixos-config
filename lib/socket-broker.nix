# A key broker's two systemd halves, shared by modules/nixos/github-app-broker
# and modules/nixos/coderabbit-broker. The pattern: a secret only `user` can
# read, used by per-connection service instances running as `user`, reached
# over a root-owned unix socket that only `clientsGroup` (and root) may
# connect to. Agents run as a client uid, so they get what the secret is for
# and never the secret.
#
#   brokers = import ../../lib/socket-broker.nix;
#   systemd.sockets.foo = brokers.brokerSocket { clientsGroup = "foo-clients"; description = "…"; path = "/run/foo/foo.sock"; };
#   systemd.services."foo@" = brokers.sessionService { user = "foo"; description = "…"; execStart = "…"; };
{
  # Per-connection instances, as `user`, confined to what talking to one
  # API needs. stdin/stdout are the accepted connection.
  sessionService = { user, description, execStart, extra ? { } }: {
    inherit description;
    serviceConfig = {
      ExecStart = execStart;
      User = user;
      Group = user;
      StandardInput = "socket";
      StandardOutput = "socket";
      StandardError = "journal";
      UMask = "0077";
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ProtectProc = "invisible";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectKernelLogs = true;
      ProtectControlGroups = true;
      ProtectClock = true;
      ProtectHostname = true;
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
      CapabilityBoundingSet = "";
      SystemCallArchitectures = "native";
      SystemCallFilter = [ "@system-service" ];
      SystemCallErrorNumber = "EPERM";
    } // extra;
  };

  # Only `clientsGroup` and root may connect. root owns the inode: an owner
  # may chmod a socket, so a client-owned one could be opened to every local
  # uid.
  brokerSocket = { clientsGroup, description, path }: {
    inherit description;
    wantedBy = [ "sockets.target" ];
    socketConfig = {
      ListenStream = path;
      Accept = true;
      SocketUser = "root";
      SocketGroup = clientsGroup;
      SocketMode = "0660";
    };
  };
}
