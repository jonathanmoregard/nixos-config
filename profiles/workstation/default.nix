# Workstation profile: everything the daily driver runs that does not depend on
# its hardware or identity. A host imports this plus its hardware modules and
# keeps only hardware-configuration.nix, swap sizing, the model module,
# networking.hostName and age.rekey's hostPubkey and localStorageDir.
#
# Two levels deep, like a host file, so the `../../` paths and the `rekeyFile`
# lines add-secret inserts resolve the same as in hosts/<name>/.
{ config, pkgs, ... }:
{
  imports = [
    # profiles/* are slices that tests can import on their own.
    ../../profiles/base.nix
    ../../profiles/keyring.nix
    ../../modules/nixos/agenix-rekey-common.nix

    ../../modules/nixos/desktop.nix
    ../../modules/nixos/laptop.nix
    ../../modules/nixos/tailscale.nix
    ../../modules/nixos/kindle.nix

    ../../modules/nixos/nixos-auto-deploy.nix
    ../../modules/nixos/build-coordination.nix
    ../../modules/nixos/memory-pressure.nix
    ../../modules/nixos/claude-agent-users.nix
    ../../modules/nixos/codex-security.nix
    # The GitHub App private key, readable only by the github-app user;
    # agents get tokens and the GitHub MCP through its sockets.
    ../../modules/nixos/github-app-broker

    # The research agent runs in a microVM, not Docker: docker-group membership is
    # root for anything running as jonathan, agents included.
    ../../modules/nixos/research-agent-microvm.nix
    ../../modules/nixos/research-agent-microvm-healthcheck.nix

    ../../modules/nixos/virtualisation-desktop.nix

    ../../modules/nixos/scraper-microvm.nix
    ../../modules/nixos/scraper-microvm-healthcheck.nix
    ../../modules/nixos/research-broker.nix
    ../../modules/nixos/security-batch/research-agent.nix
    ../../modules/nixos/security-batch/dependency-health.nix

    ../../modules/nixos/android-dev.nix

    # Overrides that apply only under `config.system.build.vm`.
    ../../modules/nixos/feature-vm.nix

    ../../modules/nixos/listen-tools.nix
    ../../modules/nixos/blog-style-neural.nix
    ../../modules/nixos/aggregator-ingest-timer.nix
    ../../modules/nixos/aggregator-schema-health.nix
    ../../modules/nixos/claude-egress-observe.nix
    ../../modules/nixos/cache-publisher.nix
  ];

  services.claudeEgressObserve.enable = true;
  # The accounts whose installations of the GitHub App agents may use: the
  # personal one (org owners go in ORG_INSTALLATIONS in
  # ~/.config/github-app/config). Installing the App anywhere else gives
  # agents nothing until it is listed here.
  services.githubAppBroker.allowedOwners = [ "jonathanmoregard" ];

  # Agenix secrets. Per-host rekey settings stay in each host file; `rekey`
  # writes one copy per host that imports this profile.

  age.secrets.deploy-ssh-key.rekeyFile        = ../../secrets/deploy-ssh-key.age;
  age.secrets.github-webhook-secret.rekeyFile = ../../secrets/github-webhook-secret.age;

  # Read into env by the research-agent-mcp wrapper's bootstrap; the .age files
  # hold the raw value (no `KEY=` prefix). jonathan-owned because the consumer
  # runs as the user.
  age.secrets.anthropic-api-key = {
    rekeyFile = ../../secrets/anthropic-api-key.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };
  age.secrets.openai-api-key = {
    rekeyFile = ../../secrets/openai-api-key.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };
  # injection-scanner's Lakera layer fails closed: a missing or empty key
  # rejects every scan, so this must be a real key. Read like the keys above.
  age.secrets.lakera-api-key = {
    rekeyFile = ../../secrets/lakera-api-key.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };
  # Third-party research keys (exa, tavily, euipo-*, ebay-*, tradera-*):
  # root-owned and read only by research-broker through LoadCredential, so
  # neither the VM nor a jonathan-uid process sees them. exa-api-key stays
  # jonathan's for the MCP's host-side fast path (depth=fast).
  age.secrets.exa-api-key = {
    rekeyFile = ../../secrets/exa-api-key.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };
  age.secrets.tavily-api-key = {
    rekeyFile = ../../secrets/tavily-api-key.age;
    owner = "root";
    group = "root";
    mode = "0400";
  };
  age.secrets.gemini-api-key = {
    rekeyFile = ../../secrets/gemini-api-key.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };
  age.secrets.claude-token = {
    rekeyFile = ../../secrets/claude-token.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };
  # No github-readonly-pat: GitHub reads use the App host token
  # (home/gh-host-token.nix). No gh-janitor-token: the rulesets bootstrap uses
  # a one-shot PAT. No ticktick-api-token: the ingest reads ~/.config/todo/env,
  # which the TickTick backend rewrites on every OAuth refresh, so a copy would
  # go stale. Enforced by checks.x86_64-linux.secrets-no-dead-credentials.
  # EUIPO OAuth2 credentials for the trademark search (via research-broker). An
  # empty file reads as "not configured" only when the tool is called, so empty
  # placeholders break nothing.
  age.secrets.euipo-client-id = {
    rekeyFile = ../../secrets/euipo-client-id.age;
    owner = "root";
    group = "root";
    mode = "0400";
  };
  age.secrets.euipo-client-secret = {
    rekeyFile = ../../secrets/euipo-client-secret.age;
    owner = "root";
    group = "root";
    mode = "0400";
  };

  # eBay Browse API (client_credentials) and Tradera keys for ebay_search and
  # tradera_search (via research-broker); empty placeholders as for EUIPO.
  # Fill with
  #   nix run .#agenix-rekey.x86_64-linux.edit-view -- edit secrets/<name>.age
  # then `rekey`.
  age.secrets.ebay-client-id = {
    rekeyFile = ../../secrets/ebay-client-id.age;
    owner = "root";
    group = "root";
    mode = "0400";
  };
  age.secrets.ebay-client-secret = {
    rekeyFile = ../../secrets/ebay-client-secret.age;
    owner = "root";
    group = "root";
    mode = "0400";
  };
  age.secrets.tradera-app-id = {
    rekeyFile = ../../secrets/tradera-app-id.age;
    owner = "root";
    group = "root";
    mode = "0400";
  };
  age.secrets.tradera-app-key = {
    rekeyFile = ../../secrets/tradera-app-key.age;
    owner = "root";
    group = "root";
    mode = "0400";
  };

  # Private half of the MCP server's ssh key into the research-agent VM; the
  # public half is in research-agent-microvm.nix.
  age.secrets.research-agent-host-key = {
    rekeyFile = ../../secrets/research-agent-host-key.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };

  # Read by the jhanas-maxxing voice server (Pipecat); the env file's
  # GOOGLE_APPLICATION_CREDENTIALS points at the GCP credentials secret below.
  age.secrets.jhanas-maxxing-env = {
    rekeyFile = ../../secrets/jhanas-maxxing-env.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };
  age.secrets.jhanas-maxxing-gcp-credentials = {
    rekeyFile = ../../secrets/jhanas-maxxing-gcp-credentials.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };

  age.secrets.gcal-ical-url = {
    rekeyFile = ../../secrets/gcal-ical-url.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };
  # Write token for the public jonathanmoregard cachix cache. Readable only
  # by the cache-publisher service user (modules/nixos/cache-publisher.nix),
  # never by jonathan or the agents running as jonathan.
  age.secrets.cachix-push-token = {
    rekeyFile = ../../secrets/cachix-push-token.age;
    owner = "cache-publisher";
    group = "cache-publisher";
    mode = "0400";
  };

  age.secrets.openrouter-jev-key = {
    rekeyFile = ../../secrets/openrouter-jev-key.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };

  age.secrets.home-assistant-mcp-token = {
    rekeyFile = ../../secrets/home-assistant-mcp-token.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };

  age.secrets.github-dependency-health-app-key = {
    rekeyFile = ../../secrets/github-dependency-health-app-key.age;
    owner = "root";
    group = "root";
    mode = "0400";
  };

  age.secrets.model-armor-sa-key = {
    rekeyFile = ../../secrets/model-armor-sa-key.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };

  # add-secret:insert-here
  # add-secret (home/add-secret.nix) writes each new age.secrets block above the
  # marker line, and refuses to run without that line.

  # research-agent microvm state. The VM's SSH host keys live on this RW
  # virtiofs share so the host's accept-new known_hosts pin stays valid across
  # VM reboots; the dir must exist before the VM boots, or virtiofsd mounts an
  # empty source. /var/lib, not ~/.local: systemd-tmpfiles refuses the jonathan
  # → root → jonathan ownership hop ("unsafe path transition").
  systemd.tmpfiles.rules = [
    # 0711 (not 0700): jonathan must traverse into tool-cache below for
    # pre-seeding and debugging. vm-ssh keeps its own 0700, so the SSH
    # host key stays root-only.
    "d /var/lib/research-agent 0711 root root -"
    "d /var/lib/research-agent/vm-ssh 0700 root root -"
    # Tool cache for the research-agent jail (PRV + Bolagsverket SQLite
    # indexes), shared RW into the VM at /tool-cache; without it each jail
    # rebuilds the large PRV index in its RAM tmpfs and runs out of space.
    # Subdirs are 0777 because jail writes arrive as a non-owner uid (bwrap
    # --unshare-user).
    "d /var/lib/research-agent/tool-cache 0755 jonathan users -"
    "d /var/lib/research-agent/tool-cache/prv 0777 jonathan users -"
    "d /var/lib/research-agent/tool-cache/bolagsverket 0777 jonathan users -"
    # The share sources are a checkout jonathan owns; on a fresh host they would
    # otherwise be created root-owned, ~/Repos included, breaking every later
    # clone. microvm.nix's own rules (10-microvm.conf) are create-only and name
    # microvm:kvm; this file (00-nixos.conf) sorts first, so these win and `d`
    # re-owns a wrong dir. No hop through root, so the unsafe-path check passes.
    "d /home/jonathan/Repos 0755 jonathan users -"
    "d /home/jonathan/Repos/research-agent 0755 jonathan users -"
    "d /home/jonathan/Repos/research-agent/reports 0755 jonathan users -"
  ];

  services.buildCoordination.enable = true;   # nix max-jobs/cores caps

  services.nixos-auto-deploy = {              # Pull-based deploy + webhook
    enable = true;
    sshKeyFile = config.age.secrets.deploy-ssh-key.path;
    webhook = {
      enable = true;
      secretFile = config.age.secrets.github-webhook-secret.path;
    };
  };

  services.claudeAgentUsers.enable = true;    # claude-agent-N users

  # `add-secret <name>`: the agenix-rekey add flow in one command
  # (home/add-secret.nix). checks.x86_64-linux.add-secret-smoke asserts that the
  # store path here is the one it tested.
  environment.systemPackages = [
    (import ../../home/add-secret.nix { inherit pkgs; })
  ];
}
