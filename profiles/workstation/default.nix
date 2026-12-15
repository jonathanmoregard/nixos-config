# Workstation profile: the daily-driver system minus the machine.
#
# Everything Dellan runs that does not depend on its hardware or its
# identity lives here, so a replacement laptop is a new hosts/<name>/
# that imports this profile plus its own hardware modules. Host files
# keep only:
#   - hardware-configuration.nix, swap sizing, the model module
#     (e.g. modules/nixos/dell-latitude-7440.nix);
#   - networking.hostName;
#   - age.rekey.hostPubkey + age.rekey.localStorageDir.
#
# Lives at profiles/workstation/default.nix (two levels deep, like a
# host file) so every `../../` path below, and the `rekeyFile` lines
# add-secret inserts, resolve the same as they did in hosts/dellan/.
{ config, pkgs, ... }:
{
  imports = [
    # Composable profiles. profiles/* hold feature slices that tests
    # can pull in independently of the rest of the host (so a test
    # only depends on what it actually exercises).
    ../../profiles/base.nix
    ../../profiles/keyring.nix
    ../../modules/nixos/agenix-rekey-common.nix

    ../../modules/nixos/desktop.nix
    ../../modules/nixos/laptop.nix
    ../../modules/nixos/tailscale.nix
    ../../modules/nixos/kindle.nix

    # CI/CD workflow modules. CI itself runs on GitHub-hosted runners
    # (ubuntu-latest); see .github/workflows/. The modules below cover
    # only the pieces that MUST live on the workstation: pull-based
    # deploy + webhook latency optimization.
    ../../modules/nixos/nixos-auto-deploy.nix
    ../../modules/nixos/build-coordination.nix
    ../../modules/nixos/memory-pressure.nix
    ../../modules/nixos/claude-agent-users.nix
    ../../modules/nixos/codex-security.nix
    # The GitHub App private key, readable only by the github-app user;
    # agents get tokens and the GitHub MCP through its sockets.
    ../../modules/nixos/github-app-broker
    # The CodeRabbit API key, root-only and handed to the broker as a systemd
    # credential; agents ask for a review of a PR head through its socket
    # (request_review).
    ../../modules/nixos/coderabbit-broker

    # research-agent microvm. The MCP server spawned by Claude Code
    # (via home/research-agent-mcp.nix) ssh's into the long-running
    # research-agent microvm for every research() call. The microvm is
    # synthesized as microvm@research-agent.service by microvm.nix.
    # No Docker on the workstation: docker-group membership is root for
    # anything running as jonathan, agents included.
    ../../modules/nixos/research-agent-microvm.nix
    ../../modules/nixos/research-agent-microvm-healthcheck.nix

    # Desktop libvirt/QEMU stack for full-OS guest VMs (Win11 + other
    # distros for onboarding-flow testing). Stateful, imperative-VM
    # sibling to microvm.nix (which is for lightweight NixOS-only
    # guests declared as flake modules).
    ../../modules/nixos/virtualisation-desktop.nix

    # scraper microvm — sibling to research-agent for JS-rendering
    # crawls. See module header for the trust-boundary rationale.
    ../../modules/nixos/scraper-microvm.nix
    ../../modules/nixos/scraper-microvm-healthcheck.nix
    # Host-side egress broker: holds the research agent's third-party API
    # keys and is the research VM's only path to them and to the scraper.
    ../../modules/nixos/research-broker.nix
    # Weekly CVE + sandbox-score sweep of both microVMs; results reach
    # Claude via /var/lib/unit-failures (modules/nixos/security-batch.nix).
    ../../modules/nixos/security-batch/research-agent.nix
    # Nightly: open Dependabot alerts, stale or red update PRs, failed
    # scheduled workflows across the active repos. Same path into Claude.
    ../../modules/nixos/security-batch/dependency-health.nix

    # Host-level Android dev tooling. Provides adb on PATH + JDK17 for
    # the AGP 8.x gradle builds in ~/Repos/intender-app and pairs with
    # the docker-android emulator the project ships in
    # infra/emulator/docker-compose.yml.
    ../../modules/nixos/android-dev.nix

    # Feature VM overrides — no-op for prod toplevel, only activates
    # under `config.system.build.vm`. See module header for usage.
    ../../modules/nixos/feature-vm.nix

    # `substack-url-tool` + `tts-tool` — Substack-article-to-MP3 CLI
    # pipeline. Both live in standalone flakes; this module installs
    # them and wraps tts-tool to inject FISH_AUDIO_API_KEY_FILE from
    # the agenix secret at runtime.
    ../../modules/nixos/listen-tools.nix

    # `blog-style-neural` — API-based neural detector channels (StyleDistance
    # via HF, Fast-DetectGPT-lite via DeepInfra) that complement the local
    # stylometric blog style-detector. Declares deepinfra-api-key + hf-token
    # agenix secrets and a wrapper that injects them at exec time.
    ../../modules/nixos/blog-style-neural.nix

    # `aggregator-ingest-timer` — ONE systemd user timer running the
    # aggregator's all-sources ingest (`ingest --all`, nine sources with
    # per-source failure isolation) every 30 min, with an OnFailure
    # desktop notification and the in-process staleness notifier wired
    # up. The CLI it runs is `pkgs.aggregator` — a uv2nix build of the rev
    # pinned as the `aggregator-src` flake input (overlays/aggregator.nix),
    # NOT the developer checkout the wrapper used to `uv run` against.
    # GitHub auth comes from gh's existing keyring entry; ticktick reads its
    # own token from ~/.config/todo/env. Neither gets a copied secret here.
    ../../modules/nixos/aggregator-ingest-timer.nix

    # `aggregator-schema-health` — hourly user timer comparing the cache's
    # schema stamp against the MCP reader's requirement and the packaged
    # writer's version. It exists because the ingest timer above cannot
    # detect this class of fault by construction: on 2026-08-27 the reader
    # moved to schema 6 while the pinned writer stayed at 5, so the writer
    # re-stamped the cache back down every 30 min and EXITED 0 doing it.
    # OnFailure never fires on a success and the in-process notifier had
    # nothing to say, so recall was 100% dead for three days in total
    # silence. Read-only: it never runs the aggregator CLI, because every
    # subcommand but `embed` calls migrate(), which writes the very stamp
    # being measured.
    ../../modules/nixos/aggregator-schema-health.nix

    # `claude-egress-observe` — phase 1 of the Claude Code egress
    # control: an nftables OUTPUT rule scoped by cgroup to
    # claude-egress.slice that LOGS every new outbound connection and
    # blocks nothing. The launcher half (the zsh functions that put the
    # session in that slice) is home/claude-egress-slice.nix. Phase 2
    # flips this to `drop` in a separate PR, using the allowlist this
    # phase's data produces.
    ../../modules/nixos/claude-egress-observe.nix

    # `klaffat-infra` — sudo-gated OpenTofu wrapper (+ install and publish
    # helpers) for the Klaffat demo host, with its eight provisioning
    # secrets encrypted to THIS host's key rather than to jonathan's user
    # key. Deliberately outside the agenix-rekey scheme so the principal an
    # AI agent runs as cannot decrypt tokens that create and destroy
    # servers. Root builds from its own mirror of the pinned remote, never
    # from jonathan's checkout; the module declares the mirror's read-only
    # GitHub token (`klaffat-github-token`, a REPLACE_ME placeholder until
    # the founder fills it) and wires it itself. See the module header.
    # profiles/base.nix now sets `security.sudo.wheelNeedsPassword = true`,
    # which is what makes the root-only secrets actually root-only; the
    # remaining gap is named in the module header (commit-signature
    # verification) and in secrets/secrets.nix (no offline recovery
    # recipient yet).
    ../../modules/nixos/klaffat-infra.nix
    ../../modules/nixos/klaffat-local-google.nix
    ../../modules/nixos/cache-publisher.nix
  ];

  services.claudeEgressObserve.enable = true;
  services.klaffatInfra.enable = true;
  # One read-only token per repo owner while klaffat moves to the org
  # (klaffat issue #168): the personal one first, the org one after it.
  services.klaffatInfra.remoteTokenFiles = [
    config.age.secrets.klaffat-github-token.path
    config.age.secrets.klaffat-github-token-org.path
  ];
  services.klaffatLocalGoogle.enable = true;
  # The accounts whose installations of the GitHub App agents may use: the
  # personal one and the klaffat org (the ORG_INSTALLATIONS owners in
  # ~/.config/github-app/config). Installing the App anywhere else gives
  # agents nothing until it is listed here.
  services.githubAppBroker.allowedOwners = [ "jonathanmoregard" "klaffat" ];

  # ---------------------------------------------------------------------
  # CI/CD workflow — agenix secret declarations (now rekey-managed).
  # Per-host rekey settings (hostPubkey, localStorageDir) stay in each
  # host file; `rekey` writes one copy per host that imports this profile.
  # ---------------------------------------------------------------------

  age.secrets.deploy-ssh-key.rekeyFile        = ../../secrets/deploy-ssh-key.age;
  age.secrets.github-webhook-secret.rekeyFile = ../../secrets/github-webhook-secret.age;

  # LLM provider + research-agent secrets consumed by the research-agent-mcp
  # wrapper. Its non-dumpable Python bootstrap reads each raw key value and
  # populates the matching env var in the final server process — `.age` files
  # contain the raw key only (no `KEY=` prefix). owner=jonathan + mode=0400
  # because the consumer runs as the user, not root.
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
  # injection-scanner L2 hosted classifier (Lakera Guard). The scanner's
  # Lakera layer is FAIL-CLOSED: if this key is missing or empty the scan
  # rejects loudly, so this must be provisioned (a real key, not an empty
  # placeholder) before injection-scanner's fail-closed Lakera lands on
  # main. Consumed by the research-agent-mcp wrapper, same raw-value
  # bootstrap pattern as the keys above.
  age.secrets.lakera-api-key = {
    rekeyFile = ../../secrets/lakera-api-key.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };
  # Third-party research API keys (exa, tavily, euipo-*, ebay-*,
  # tradera-*): read by research-broker.service through LoadCredential
  # (modules/nixos/research-broker.nix), which PID 1 does as root; the
  # research VM never sees them. Root-owned, so a compromised jonathan-uid
  # process cannot read them either. exa-api-key is the exception: the
  # research-agent MCP server's host-side fast path (depth=fast) also
  # reads it, so it stays jonathan's.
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
  # No github-readonly-pat here. GitHub reads go through the App host token
  # (home/gh-host-token.nix), minted and rotated by gh-token.service; the
  # aggregator invokes only fixed GET search endpoints through that wrapper.
  # Enforced by secrets-no-dead-credentials. No gh-janitor-token either: the
  # installer's rulesets bootstrap uses a one-shot PAT it never stores.
  # No ticktick-api-token here on purpose. The aggregator's ticktick ingest
  # reads TICKTICK_ACCESS_TOKEN from ~/.config/todo/env, the same store
  # ~/.claude/todo/backends/ticktick.py rewrites whenever it refreshes the
  # OAuth token. An agenix copy would be a snapshot of a moving value.
  # Enforced by checks.x86_64-linux.secrets-no-dead-credentials.
  # EUIPO OAuth2 credentials for the research-agent's trademark search
  # (EU trademark register REST API, called by research-broker). Both
  # files are empty placeholders until the EUIPO developer-portal
  # subscription is approved — an empty value reads as "not configured"
  # only when the tool is actually called, so leaving these unset does
  # not break any existing research path.
  # When the keys land, replace the file contents with
  # `agenix -e euipo-client-id.age` / `euipo-client-secret.age`.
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

  # eBay Browse API (client_credentials) and Tradera API keys for the
  # research-agent's shopping search (ebay_search / tradera_search, via
  # research-broker). Same placeholder model as EUIPO above: an empty
  # file reads as "not configured". Fill with
  # `nix run .#agenix-rekey.x86_64-linux.edit-view -- edit secrets/<name>.age`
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

  # Private half of the SSH keypair the MCP server uses to ssh into the
  # research-agent microvm. Matching public key is plaintext inside
  # modules/nixos/research-agent-microvm.nix as authorized_keys.
  age.secrets.research-agent-host-key = {
    rekeyFile = ../../secrets/research-agent-host-key.age;
    owner = "jonathan";
    group = "users";
    mode = "0400";
  };

  # jhanas-maxxing voice AI server secrets (Pipecat). User-space server
  # reads /run/agenix/jhanas-maxxing-env via python-dotenv; the env file's
  # GOOGLE_APPLICATION_CREDENTIALS line points at the GCP credentials secret
  # below in the same agenix runtime directory.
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

  # `add-secret` inserts new `age.secrets.<name>` blocks immediately
  # ABOVE this marker. Do not remove — the tool refuses to insert
  # without it. See home/add-secret.nix + skill doc
  # ~/.claude/skills/nixos-agenix-secret/SKILL.md.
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

  age.secrets.klaffat-github-token-org = {
    rekeyFile = ../../secrets/klaffat-github-token-org.age;
    owner = "root";
    group = "root";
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

  # ---------------------------------------------------------------------
  # research-agent microvm — persisted state.
  #
  # The VM's SSH host keys live on this virtiofs RW share so the
  # host-side `known_hosts` pin (StrictHostKeyChecking=accept-new in
  # the MCP server's ssh command — pinned on first connect, then
  # verified strictly) remains valid across VM reboots. The dir must
  # exist before the microvm boots, otherwise virtiofsd mounts an
  # empty source and services.openssh fails to write its hostKey path.
  #
  # /var/lib (not /home/jonathan/.local/) because systemd-tmpfiles
  # refuses to canonicalize across an ownership boundary
  # (jonathan → root → jonathan) — fails with "unsafe path transition".
  # /var/lib has no such hop and is the conventional spot for daemon
  # state anyway.
  # ---------------------------------------------------------------------
  systemd.tmpfiles.rules = [
    # 0711 (not 0700): jonathan must traverse into tool-cache below for
    # pre-seeding and debugging. vm-ssh keeps its own 0700, so the SSH
    # host key stays root-only.
    "d /var/lib/research-agent 0711 root root -"
    "d /var/lib/research-agent/vm-ssh 0700 root root -"
    # Persistent tool cache for the research-agent jail (PRV +
    # Bolagsverket SQLite indexes). Shared RW into the microvm at
    # /tool-cache and bind-mounted into the bwrap jail by run-agent.sh.
    # Without persistence each jail rebuilds the ~888 MiB PRV index into
    # its RAM-backed tmpfs — which is also how bolagsverket_search died
    # with "database or disk is full" (2026-07-06).
    # Subdirs are 0777 because writes from inside the jail arrive as a
    # non-owner uid (bwrap --unshare-user; same empirical reason
    # run-agent.sh chmods its report file 666).
    "d /var/lib/research-agent/tool-cache 0755 jonathan users -"
    "d /var/lib/research-agent/tool-cache/prv 0777 jonathan users -"
    "d /var/lib/research-agent/tool-cache/bolagsverket 0777 jonathan users -"
    # The research-agent/scraper virtiofs share sources are a git
    # checkout jonathan owns. On a fresh host (tuxedo, 2026-09-29) they
    # did not exist yet and got created root-owned — ~/Repos included —
    # so every later clone/rsync into ~/Repos failed with EACCES.
    # microvm.nix's own rules (10-microvm.conf) are create-only and name
    # microvm:kvm; this file (00-nixos.conf) sorts first, so these win
    # and `d` re-owns a dir that was already created wrong. No hop
    # through root (/home → jonathan → jonathan), so tmpfiles'
    # unsafe-path-transition check does not apply.
    "d /home/jonathan/Repos 0755 jonathan users -"
    "d /home/jonathan/Repos/research-agent 0755 jonathan users -"
    "d /home/jonathan/Repos/research-agent/reports 0755 jonathan users -"
  ];

  # ---------------------------------------------------------------------
  # CI/CD workflow — service options.
  # ---------------------------------------------------------------------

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

  # ---------------------------------------------------------------------
  # Host-level tools on PATH.
  #
  # `add-secret <name>` — one-command wrapper for the agenix-rekey add
  # flow (host-file edit → encrypt → rekey → commit → PR). See
  # home/add-secret.nix + ~/.claude/skills/nixos-agenix-secret/SKILL.md.
  # Smoke-tested via checks.x86_64-linux.add-secret-smoke; the smoke
  # harness asserts the store path here matches the one it tested
  # (drift gate).
  # ---------------------------------------------------------------------
  environment.systemPackages = [
    (import ../../home/add-secret.nix { inherit pkgs; })
  ];
}
