{ config, lib, pkgs, ... }:
# cache-publisher: push locally built outputs of public GitHub repos to the
# public jonathanmoregard Cachix cache, and never a private repo's.
#
# Provenance is established forwards, never from store paths, which record no
# repo of origin. The pre-push hook (home/cache-publisher-enqueue.nix) and an
# hourly scan only drop `owner/repo sha` lines into a spool jonathan can write
# but not list or read. The publisher (scripts/cache-publisher.py), as its own
# user, re-derives everything from GitHub anonymously. Only cache-publisher can
# read the Cachix token. Gates, each defaulting to skip, named by letter in the
# script:
#   a. anonymous GET /repos/o/r says public; a private repo answers 404, so this
#      fails closed.
#   b. the commit is anonymously fetchable (else retry, expire after 48 h).
#   c. evaluation in a separate, initially empty store
#      (/var/lib/cache-publisher/evalstore): no tokens or netrc, cache.nixos.org
#      as the only substituter, pure restricted eval, no IFD, no route to
#      loopback, LAN or tailnet. Every lock input must be a public GitHub input
#      at a public rev or an allowlisted tarball. No flake.nix, nothing to publish.
#   d. outputs come from each derivation in that store, never from the flake's
#      stated outPath, which pure eval lets be any string. Input-addressed paths
#      hash the recipe, so an equal local path was built from that public
#      recipe. Only paths built here, not fixed-output, not on cache.nixos.org,
#      with over 1 MiB of closure it lacks. Nothing built yet stays queued: the
#      pre-push hook routinely beats the build.
#   e. every fixed-output derivation is on cache.nixos.org or downloaded now,
#      anonymously, into that store. A URL proves nothing: dependents use the
#      hash. __noChroot and __impure derivations reject.
#   f. just before `cachix push --omit-deriver`, the repo, the commit and every
#      GitHub lock input at its rev are re-asked of GitHub, uncached.
#
# Residual risks, accepted rather than gated:
#   - a drvPath left in the shared eval store by an earlier entry is audited as
#     that entry's repo; a per-entry store would close it at the cost of
#     repeating every eval and download;
#   - `allowed-uris` matches the `github:` input type, so builtins.fetchTree
#     with a `host` attribute can make one anonymous GET to a public host;
#     audit_lock checks host only for lock inputs;
#   - a bug in the audit code (tests/cache-publisher/*);
#   - secrets committed to a public repo end up in its outputs;
#   - a sandbox escape in this host's builder, which produced the bytes;
#   - sandbox-paths and nix.conf settings NIX_CONFIG_FRESH does not pin are
#     inherited from the host;
#   - an output pushed while a repo was public stays fetchable after it turns
#     private.
let
  cfg = config.services.cache-publisher;
  base = "/var/lib/cache-publisher";
  spool = "${base}/queue";
  py = "${pkgs.python3}/bin/python3";
  script = ../../scripts/cache-publisher.py;
  home = config.users.users.jonathan.home;
  # Public resolvers for the publisher's mount namespace: the host's DNS is
  # Tailscale's 100.100.100.100, an address inside a range the publisher
  # must not reach (see IPAddressDeny).
  publicResolv = pkgs.writeText "cache-publisher-resolv.conf" ''
    nameserver 9.9.9.9
    nameserver 149.112.112.112
    nameserver 2620:fe::fe
  '';
  common = {
    CP_SPOOL = spool;
    CP_STATE = "${base}/state";
    CP_CACHE = "jonathanmoregard";
    CP_SYSTEM = pkgs.stdenv.hostPlatform.system;
  };
  # No /proc- or /dev-masking options (PrivateDevices, ProtectKernel*,
  # ProtectControlGroups): the publisher realises fixed-output derivations in its
  # own store, and the Nix build sandbox then cannot mount /proc ("Mount too
  # revealing"). vm-cache-publisher covers this.
  hardening = {
    NoNewPrivileges = true;
    ProtectSystem = "strict";
    PrivateTmp = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" ];
  };
in
{
  options.services.cache-publisher.tokenFile = lib.mkOption {
    type = lib.types.str;
    default = config.age.secrets.cachix-push-token.path;
    defaultText = lib.literalExpression "config.age.secrets.cachix-push-token.path";
    description = "Cachix write token for the cache, readable only by cache-publisher.";
  };

  config = {
    # Gate (d) trusts that a local output with the anonymous recipe's path
    # holds only what that recipe can produce. That needs every local build
    # sandboxed: no host files, no network outside fixed-output fetches.
    assertions = [{
      assertion = config.nix.settings.sandbox == true;
      message = "cache-publisher requires nix.settings.sandbox = true: unsandboxed local builds could embed host state in outputs it publishes.";
    }];

    users.groups.cache-publisher = { };
    users.groups.cache-spool = { };
    users.users.cache-publisher = {
      isSystemUser = true;
      group = "cache-publisher";
      extraGroups = [ "cache-spool" ];
      home = base;
    };
    users.users.jonathan.extraGroups = [ "cache-spool" ];

    # queue: setgid + sticky, group may create (w+x) but not list (no r).
    systemd.tmpfiles.rules = [
      "d ${base} 0711 cache-publisher cache-publisher -"
      "d ${spool} 3730 cache-publisher cache-spool -"
      "d ${base}/state 0700 cache-publisher cache-publisher -"
    ];

    systemd.services.cache-publisher = {
      description = "Push public GitHub repos' local Nix builds to the public Cachix cache";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      path = [ config.nix.package pkgs.cachix ];
      environment = common // {
        CP_TOKEN_FILE = cfg.tokenFile;
        HOME = base;
      };
      serviceConfig = hardening // {
        Type = "oneshot";
        User = "cache-publisher";
        # "Anonymous" must also mean "from outside": an evaluation-time fetch
        # or fixed-output build (they run in this cgroup) must not reach
        # loopback, the LAN or the tailnet, where unauthenticated private
        # artifacts could live. Only the public internet answers.
        IPAddressDeny = [
          "localhost" "link-local" "multicast"
          "0.0.0.0/8" "10.0.0.0/8" "100.64.0.0/10" "172.16.0.0/12" "192.168.0.0/16"
          "fc00::/7"
        ];
        BindReadOnlyPaths = [ "${publicResolv}:/etc/resolv.conf" ];
        Group = "cache-publisher";
        ExecStart = "${py} ${script} run";
        ProtectHome = true;
        ReadWritePaths = [ base ];
        MemoryMax = "2G";
        Nice = 10;
        IOSchedulingClass = "idle";
        TimeoutStartSec = "2h";
      };
    };

    # New spool entries start a run; the timer retries deferred entries.
    # PathChanged, not DirectoryNotEmpty: an entry the publisher cannot
    # remove (a directory jonathan made) must not re-trigger it forever.
    systemd.paths.cache-publisher = {
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathChanged = spool;
    };
    systemd.timers.cache-publisher = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitInactiveSec = "15min";
      };
    };

    # Safety net for pushes that skipped the hook (--no-verify, GUI clients).
    systemd.services.cache-publisher-scan = {
      description = "Enqueue pushed HEADs of local GitHub checkouts for cache-publisher";
      path = [ pkgs.git ];
      environment = common // {
        CP_SCAN_ROOTS = "${home}/Repos ${home}/worktrees ${home}/Repos/nixos-config-worktrees";
      };
      serviceConfig = hardening // {
        Type = "oneshot";
        User = "jonathan";
        ExecStart = "${py} ${script} scan";
        ProtectHome = "read-only";
        ReadWritePaths = [ spool ];
        MemoryMax = "256M";
        Nice = 10;
      };
    };
    systemd.timers.cache-publisher-scan = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "15min";
        OnUnitActiveSec = "1h";
      };
    };
  };
}
