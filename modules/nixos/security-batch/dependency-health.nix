# Nightly dependency health of every active repo the configured GitHub App
# installations see: open Dependabot alerts, Dependabot PRs that are stale
# (> 7 days) or red, and scheduled workflows whose latest default-branch run
# failed. Logic: dependency-health.sh.
#
# Accepting happens in GitHub (dismiss the alert, `@dependabot ignore`, close
# the PR), so there is no accepted.txt.
#
# The key belongs to a dedicated GitHub App with read-only Dependabot alerts,
# Pull requests, Actions and Metadata and no other access, so it can only read.
# The private key is the agenix secret github-dependency-health-app-key (root,
# 0400, profiles/workstation/default.nix), handed over by LoadCredential;
# gh-token mints one short-lived installation token per owner per run.
{ config, lib, pkgs, ... }:
let
  app = {
    id = 5578924;
    installations = {
      jonathanmoregard = 177815240;
    };
  };
  keySecret = "github-dependency-health-app-key";
  runnerConfig = pkgs.writeText "dependency-health.json" (builtins.toJSON {
    app_id = app.id;
    inherit (app) installations;
  });
in
{
  imports = [ ../security-batch.nix ];

  services.securityBatch.dependency-health = {
    schedule = "*-*-* 04:30";
    # One installation-token mint and repository listing per owner, then a
    # few REST GETs per active repo.
    timeout = "15min";
    acceptHint = "accept in GitHub: dismiss alert or @dependabot ignore";
    credentials = lib.optionalAttrs (config.age.secrets ? ${keySecret}) {
      github-app-key = config.age.secrets.${keySecret}.path;
    };
    # System units get no SSL_CERT_FILE; name the trust store instead of relying
    # on each client's built-in search path.
    serviceConfig.Environment = [ "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt" ];
    script = pkgs.writeShellApplication {
      name = "security-batch-dependency-health";
      runtimeInputs = [ pkgs.gh pkgs.gh-token pkgs.jq pkgs.gnugrep pkgs.coreutils ];
      text = ''
        set -- ${runnerConfig}
      '' + builtins.readFile ./dependency-health.sh;
    };
  };
}
