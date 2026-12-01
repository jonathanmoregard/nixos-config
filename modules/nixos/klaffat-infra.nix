# klaffat-infra — sudo-gated OpenTofu provisioning for the Klaffat demo host.
#
# Contract: ~/.local/state/claude-tasks/kablong/klaffat-infra-contract.md
# Design:   ~/.local/state/claude-tasks/kablong/adopt-provisioning.md
# Gate:     nix build .#checks.x86_64-linux.vm-klaffat-infra
#
# ── The property this module exists to establish ──────────────────────
#
# An AI agent operates the klaffat repo as jonathan. The provisioning
# credentials (Hetzner + Cloudflare API tokens, the OpenTofu state
# encryption passphrase, the AWS credentials) must therefore NOT be
# decryptable by jonathan. Every other secret in this repo is rekey-
# managed and encrypted to jonathan's USER key (see
# modules/nixos/agenix-rekey-common.nix) — i.e. to exactly the principal
# the agent runs as. That is fine for API keys the agent is meant to
# use; it is wrong for credentials that can create and destroy servers.
#
# So the eight secrets below deliberately do NOT go through agenix-rekey.
# They are plain `age.secrets.<n>.file` entries whose ciphertext is
# encrypted straight to dellan's HOST key
# (/etc/ssh/ssh_host_ed25519_key.pub, recipients in secrets/secrets.nix),
# decrypted at activation by root, and mounted 0400 root:root under
# /run/agenix. jonathan cannot read them; only a root process can.
#
# The only way to spend those credentials is `sudo klaffat-infra …`,
# whose sudoers rule carries no NOPASSWD and whose timestamp is not
# cached (timestamp_timeout=0, timestamp_type=tty). Every credentialed
# run is therefore one deliberate password entry by the founder.
#
# ── Builds never run on the demo host ─────────────────────────────────
#
# Founder decision, 2026-09-05: the host substitutes, it does not build.
# `sudo klaffat-publish [rev]` builds the host's toplevel HERE, signs the
# closure with a root-only Nix signing key, and pushes it to the
# S3 binary cache; the host pulls with its own read-only IAM user and
# trusts the signing key's PUBLIC half.
#
# GitHub Actions publishes the same way on push:main, but authenticates by
# OIDC role assumption (no repository secrets — on a private Free repo a
# same-repo PR workflow can read those, so a long-lived credential there
# would be readable by anything that can open a PR) and fetches the
# signing key from AWS Secrets Manager. `sudo klaffat-publish
# --upload-signing-key` is the one path that puts the key there, from the
# root-only agenix copy, behind the same password. Terraform manages only
# the secret's existence, so the key never enters tofu state either.
#
# ── Why profiles/base.nix now requires a sudo password ────────────────
#
# It used to set `security.sudo.wheelNeedsPassword = false`, i.e.
# `%wheel ALL=(ALL:ALL) NOPASSWD: ALL`, and jonathan is in wheel. That
# rule let ANY process running as jonathan do
# `sudo cat /run/agenix/klaffat-hcloud-token` with no password — which
# defeated this module's entire premise, because the secrets are only as
# safe as the weakest path to root.
#
# The per-command rules below would still have prompted (sudoers is
# last-match-wins and these rules are emitted AFTER the wheel rule), but
# that only gates the wrappers, not the files. So `wheelNeedsPassword` is
# now `true` — founder-approved, 2026-09-05. The daily-driver consequence
# is real: every `sudo` on dellan now asks for a password. The lane
# asserts `sudo -n true` FAILS for jonathan, so a future revert cannot
# quietly reopen the hole.
#
# ── What "provenance" means here: root builds from ITS OWN mirror ─────
#
# The credentials above are spent on code, and which code is the whole
# question. Two earlier designs answered it by looking at the founder's
# checkout at /home/jonathan/Repos/klaffat, and both were reproduced as
# bypassable on 2026-09-05:
#
#   1. LOCAL facts — `git status --porcelain` empty and HEAD on a branch
#      named `main`. Both are things the `jonathan` user (the agent)
#      arranges for itself; an unsigned local commit passed and reached
#      `tofu` as uid 0 with every TF_VAR_* exported.
#   2. SERVER facts about the local tree — root asked GitHub for main's
#      tip, required HEAD to equal it, then ran `tofu` IN THE CHECKOUT.
#      The sha matched; the FILES did not have to. `git status` reports
#      neither a `*.tf` hidden through `.git/info/exclude` nor a tracked
#      one edited under `update-index --skip-worktree`, and OpenTofu reads
#      the directory, not the commit.
#
# The deeper problem is common to both, and to every "read the founder's
# repository more carefully" fix that could follow: ROOT RUNNING GIT
# INSIDE A REPOSITORY ANOTHER USER OWNS. `-c safe.directory=<repo>`
# re-enables exactly what git's dubious-ownership check (CVE-2022-24765)
# exists to stop — loading that repository's own configuration — and that
# configuration executes code. Measured with git 2.55.0, each trigger a
# jonathan-writable file, each command running as the invoking user:
#
#   - `core.fsmonitor` in .git/config runs on `git status`, even under
#     GIT_OPTIONAL_LOCKS=0. The previous gate's clean-tree check was a
#     root-exec primitive.
#   - `filter.<x>.smudge` in .git/config plus `* filter=x` in
#     .git/info/attributes runs on `git archive` AND on `git worktree
#     add`, and the extracted files are whatever it printed.
#   - `export-ignore` in .git/info/attributes silently drops files from
#     `git archive`.
#   - `.git/hooks/post-checkout` runs on `git worktree add` — the
#     previous klaffat-publish.
#
# So root no longer opens the founder's checkout AT ALL. It keeps its own
# bare mirror at ${mirrorDir} (0700 root), refreshed from
# `services.klaffatInfra.repoRemoteUrl` — a URL only root can change —
# with the read-only token below, on EVERY privileged run:
#
#   klaffat-infra          `git archive` of deploy/ at main's tip into a
#                          fresh 0700 directory — the whole deploy tree,
#                          because hetzner.tf reads ../cloudflare-ips.json
#                          (measured: archiving deploy/terraform alone made
#                          every plan die on that file) — verified entry by
#                          entry against the commit (regular files only, blob
#                          shas equal) before `tofu` runs in deploy/terraform.
#                          Committed content only; nothing on disk in the
#                          founder's tree is ever read.
#
# That verification compares RAW BYTES to the blob, with
# `git hash-object --no-filters`. A committed `.gitattributes` is part of
# the reviewed tree, but it still gets a vote on what `git archive` writes
# to disk: `export-ignore` drops a file, `export-subst` and `ident`
# rewrite one, `text`/`eol` rewrite line endings, `filter` runs a smudge
# command. Measured with git 2.55.0 on 2026-09-06 in a scratch bare repo
# with `deploy/.gitattributes` = `* text=auto eol=crlf`: `git archive`
# wrote CRLF while the blob held LF, and hash-object — cwd in the
# extracted tree, `--git-dir` on the bare mirror — applied no inverse
# conversion (identical shas with and without `--no-filters`), so the
# refusal fired. `--no-filters` makes that independent of what a future
# git decides the cwd is, rather than a property observed once. The real
# klaffat tree has NO .gitattributes (checked the same day:
# `git ls-files | grep -i gitattributes` is empty), so this refuses
# nothing that exists today.
#   klaffat-publish        `nix build git+file://<mirror>?rev=<sha>#…` —
#                          the exact commit. No worktree, no hooks, no
#                          ownership bookkeeping in the founder's .git.
#   klaffat-infra-install  the same flakeref shape, handed to
#                          nixos-anywhere.
#
# Every git that runs as root now runs with ROOT's configuration against
# ROOT's repository. The mirror's `.gitattributes` and
# `.terraform.lock.hcl` are the committed, reviewed ones. What the founder
# has checked out is irrelevant to all four wrappers: each prints the sha
# it is about to use and where it came from, and an unpushed commit simply
# does not run. There is no `-c safe.directory` anywhere in this file, and
# the lane asserts there is not.
#
# The fetch fails CLOSED. A mirror that cannot be refreshed is not used —
# no fallback to whatever it held last time — so an offline laptop or a
# revoked token refuses rather than applying a stale `main`.
#
# NEXT STEP, not done here: verify the COMMIT SIGNATURE. "the tip of main
# on the server" is only as good as the branch protection in front of it;
# a signed-commit requirement would make the gate independent of GitHub's
# access control too. The founder has no signing key configured, and
# inventing one on his behalf would be worse than the gap, so this is
# deliberately left for a follow-up.
#
# ── The credential the mirror fetch needs ─────────────────────────────
#
# The klaffat repository is PRIVATE, so an anonymous fetch gets 401.
# `services.klaffatInfra.remoteTokenFile` names a root-only file holding a
# read-only GitHub token; by default that is the eighth agenix secret,
# `klaffat-github-token`, which ships as an encrypted `REPLACE_ME`
# placeholder until the founder edits the real token in (see
# secrets/secrets.nix). The token reaches git through a credential
# helper — never argv, which the process table exposes — and is only ever
# offered to the pinned URL. Until it is real the fetch fails and every
# wrapper refuses: fail-closed by construction, never a fallback to local
# refs it cannot trust.
#
# ── Why no KLAFFAT_INFRA_ALLOW_BRANCH escape hatch ────────────────────
#
# The contract permits a branch override only if sudo is granted
# `setenv`/`env_keep` for that one variable. The rule below has no SETENV
# tag (and must not have one — SETENV on a root-only wrapper is a
# straightforward privilege-escalation surface), sudo's env_reset drops
# the caller's environment, so the variable could never arrive. The
# escape hatch is therefore omitted entirely rather than shipped dead.
#
# ── Which credentials each OpenTofu verb sees ─────────────────────────
#
# `console` is not offered. It evaluates any expression with the
# variables bound, and `nonsensitive(var.hcloud_token)` prints the token
# — `sensitive = true` is a display hint, not a boundary. Reproduced
# 2026-09-05 against the real wrapper.
#
# `fmt` is not offered either: it rewrites files in a working directory
# this wrapper deletes on exit, so it would report changes and discard
# them. Formatting belongs in the dev shell, committed like any edit.
#
# The verbs that remain get credentials by what they can DO, never by
# what they are called: the two provider tokens go only to verbs that
# instantiate providers (plan, apply, refresh, import, destroy); the AWS
# key pair and the state passphrase go to every verb that touches state;
# validate and version get nothing. What this does NOT close, and is
# documented rather than pretended away: `show`, `output -json` and
# `state pull` print whatever the STATE holds (the demo host's read-only
# IAM key, for instance). That is what the state is for, and reading it
# costs the same sudo password as `apply`.
#
# `destroy` and `apply -destroy` are confirmed at /dev/tty. The destroy
# flag is recognised by PREFIX — any `-destroy…` or `--destroy…` argument
# counts — because OpenTofu parses booleans with Go's strconv.ParseBool,
# which also accepts `1`, `t`, `T`, `True` and `TRUE`; a list of spellings
# is exactly the kind of gate that leaks (`apply -destroy=1` walked past
# the first one). `-destroy=false` therefore asks for confirmation too,
# which costs a phrase and nothing else.
#
# ── What ARGUMENTS reach OpenTofu: an allowlist, per verb ─────────────
#
# The verb was the only word this wrapper used to read. Everything after
# it went to root's `tofu` unexamined, which made argv a second, unguarded
# input channel into the same credentialed process — reproduced 2026-09-06
# against the real generated wrapper:
#
#   - `plan -var github_repo=attacker/x` and
#     `-var-file=<a file the founder's user can write>` both override the
#     value the committed `demo.auto.tfvars` authored, and
#     `apply -auto-approve -var …` commits it. In the real klaffat tree
#     `github_repo` is the `sub` claim of the OIDC role allowed to read
#     the NAR signing key (deploy/terraform/aws.tf), i.e. the key that
#     decides what the demo host installs and runs as root.
#   - `state push <a founder-writable file>` is READ by root's tofu and
#     written over the encrypted remote state.
#   - `init -plugin-dir=<a founder-writable dir>` makes that directory the
#     ONLY place root's tofu looks for provider binaries, and
#     `init -from-module=<dir>` copies configuration from outside the
#     verified commit into the working directory.
#
# So argv after the verb is ALLOWLISTED, per verb, token by token, in the
# same place the verb is checked: before the mirror is fetched and before
# a single secret is read. Not a deny-list — round 6 watched `-destroy=1`
# walk past four literal spellings of one flag, and a list of bad
# spellings is only ever as long as the last review. Value flags are taken
# only in the one-token `-name=value` form (a value in its own argument
# cannot be checked against its flag), `--` is refused, and the only path
# a caller may name at all is a saved plan under ${plansDir} — one
# root-only directory, one name segment, no subdirectories (see "Where
# plan files live" below).
#
# What the allowlist leaves out is what the design never needed:
# variables come from the committed `*.auto.tfvars` and from the `TF_VAR_*`
# this wrapper exports out of /run/agenix; providers come from the
# committed `.terraform.lock.hcl`; state comes from the committed backend.
# `-var`, `-var-file`, `-plugin-dir`, `-from-module`, `-backend-config`,
# `-state`/`-state-out`/`-backup`, `-chdir`, `state push`,
# `state replace-provider`, `workspace new`/`delete` and `providers mirror`
# are therefore refused by construction, not by name-matching.
#
# `TF_CLI_ARGS` and `TF_CLI_ARGS_<verb>` cannot be used to smuggle flags
# past the allowlist: sudo's `env_reset` drops the caller's environment
# (the rules below carry no SETENV and keep only SSH_AUTH_SOCK, for the
# install command), and rootOnlyPreamble unsets every `TF_*` and `AWS_*`
# anyway, for the direct-root case too.
#
# ── Where plan files live, and what that closes ───────────────────────
#
# CLOSED as of round 8: the write-what-where and the read-what-where that
# `-out=`, `apply <path>` and `show <path>` used to be. Their shape was
# `[[ "$2" == /* ]]` — a leading slash and nothing more — so any absolute
# path the founder (or an agent holding one sudo password) typed was
# opened by root's tofu. Reproduced 2026-09-06 against the real generated
# wrapper: `plan -out=/etc/ssh/ssh_host_ed25519_key` exited 0 having
# replaced a 35-byte canary file with a 1526-byte plan zip, and
# `-out=/run/agenix/klaffat-cloudflare-api-token` replaced the wrapper's
# OWN secret the same way; `apply <file>` and `show <file>` opened
# whatever root could read (tofu's parser rejected a non-plan file without
# echoing it, but the open happened either way).
#
# Now those three values must match ${plansDir}/<name> — one root-only
# 0700 directory, one name segment starting with a letter, digit, `_` or
# `-`, continuing with those plus `.`. That refuses `..`, `.`, dotfiles, a
# further `/` (no subdirectories), a trailing `/`, whitespace, and every
# path outside the directory. The check is deliberately LEXICAL, with no
# realpath and no stat: the directory is root-only, so a symlink inside it
# could only have been planted by root, and a filesystem lookup at check
# time would just be a second thing to get wrong. Root writes and reads
# plan files nowhere else.
#
# THE RESIDUAL that remains, documented rather than pretended away:
#
#   1. `apply <plan>` still applies a plan file this wrapper cannot
#      inspect from argv. It can only ever be a plan ROOT ITSELF wrote:
#      plans are encrypted with the state passphrase (klaffat
#      deploy/terraform/versions.tf, `plan { enforced = true }`), which
#      lives in /run/agenix at 0400 root, so the founder cannot forge one
#      — but a saved DESTROY plan applies with neither the `destroy
#      klaffat` phrase nor OpenTofu's own approval prompt. The founder who
#      saved the plan is the founder applying it. Closing this means
#      reading the plan file, which is a bigger change than this round
#      takes on.
#   2. The wrapper never empties ${plansDir}. Plan files accumulate there
#      at 0600 root:root until the founder removes them. Deliberately no
#      cleanup here: a wrapper that deleted files by age or count would be
#      a second, unreviewed destructive path running under the same sudo
#      password, and `rm` is the founder's to type.
#
# ── The install wrapper's ssh identity ────────────────────────────────
#
# nixos-anywhere has to ssh to the fresh box as root, and root on the
# laptop has no key of its own: the server's authorized key is the
# founder's (`founder_public_key` in variables.tf). So the sudo rule for
# klaffat-infra-install — and ONLY that rule — keeps SSH_AUTH_SOCK, and
# root's ssh signs with whatever the founder has loaded in ssh-agent
# (`ssh-add ~/.ssh/klaffat-deploy`). This grants nothing new: a process
# running as the founder can already use that agent. It is scoped to the
# one command that needs it; the OpenTofu and publish wrappers run under
# a plain env_reset.
#
# "ONLY that rule" is a claim about the WHOLE sudoers file, not just the
# lines this module writes, and nixpkgs has a global
# `env_keep+=SSH_AUTH_SOCK` of its own — emitted by
# `security.pam.sshAgentAuth`, which dellan does not enable. Enabling it
# anywhere would widen the variable to every sudo command on the laptop
# and this header would quietly become false, so the lane no longer greps
# for the command-scoped line: it collects EVERY sudoers line containing
# both `env_keep` and `SSH_AUTH_SOCK` and asserts the list is exactly the
# one line below.
#
# ── The install wrapper's target is confirmed at the terminal ─────────
#
# klaffat-infra-install stages the demo host's PRIVATE ssh identity into
# an --extra-files directory and hands it, together with root on a fresh
# machine, to whatever answers at the address in argv. The IP validation
# proves the argument is an address; nothing can prove it is the RIGHT
# address. So the founder retypes it: after the mirror is refreshed and
# before the host key is read, the wrapper prints `root@<ip>`, the
# revision and the flakeref to /dev/tty and requires the literal phrase
# `install <ip>` back. Same mechanism as `destroy klaffat`, same reason —
# a pipe cannot answer /dev/tty, and no controlling terminal means the run
# is refused rather than confirmed by default. Nothing is read or staged
# before the answer, so a refusal leaves no key anywhere.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.klaffatInfra;

  # Root-only state. Holds the bare mirror, TF_DATA_DIR and the per-run
  # archive directories. Nothing here is readable by jonathan, and nothing
  # the wrappers write lands anywhere else.
  stateDir = "/var/lib/klaffat-infra";
  dataDir = "${stateDir}/terraform.d";
  mirrorDir = "${stateDir}/klaffat.git";
  iamSeedReportDir = "/run/klaffat-iam-seed";

  # THE ONLY DIRECTORY ROOT WRITES OR READS A PLAN FILE IN. 0700 root, so
  # nothing jonathan can write is reachable through it, and — because the
  # `PLAN` shape below is the literal prefix plus a single name segment —
  # `-out=`, `apply <plan>` and `show <plan>` cannot name anything else.
  # Round 8 measured what the previous shape (leading slash only) allowed:
  # `plan -out=/etc/ssh/ssh_host_ed25519_key` had root's tofu open that
  # path O_TRUNC and replace it with a 1526-byte plan zip, and the
  # wrapper's own /run/agenix secret went the same way.
  plansDir = "${stateDir}/plans";

  # CONTRACT v2 (2026-09-05): AWS, region eu-north-1. `klaffat-tofu-state`
  # is clickops-created with versioning ON (so it is never managed by the
  # state it holds, and its own history needs no wrapper support);
  # `klaffat-nix-cache` is Terraform-managed.
  awsRegion = "eu-north-1";
  bucket = "klaffat-tofu-state";

  # The Nix binary cache the demo host substitutes from. Builds never run on
  # the host (founder decision, 2026-09-05) — the laptop, or GitHub Actions
  # via OIDC, builds and signs; the host trusts the signing key's PUBLIC
  # half and reads with its own read-only IAM user.
  cacheBucket = "klaffat-nix-cache";
  cacheUrl = "s3://${cacheBucket}?region=${awsRegion}";

  # AWS Secrets Manager secret holding the signing key, so the Actions
  # publish workflow signs with the SAME key as the laptop. Terraform
  # manages the secret's existence; its value is written exactly once, by
  # `sudo klaffat-publish --upload-signing-key`, from the root-only agenix
  # copy — so the plaintext never passes through Terraform state or CI.
  #
  # THE SPELLING IS LOAD-BEARING and must match, exactly, three things in
  # the klaffat repo: the `name` of `aws_secretsmanager_secret.nix_signing_key`
  # in deploy/terraform/aws.tf (which is the only thing that CREATES it),
  # the `--secret-id` in .github/workflows/publish.yml, and the agenix
  # secret name. It was `klaffat/nix-signing-key` here until 2026-09-05 —
  # a spelling nothing else used. Reproduced against an inert Secrets
  # Manager model: `put-secret-value` answered ResourceNotFoundException
  # and exited 254, because that call does NOT create a missing secret. So
  # the key never reached Actions, no closure was ever signed, and the demo
  # host — which only substitutes — could install nothing.
  signingKeySecretId = "klaffat-nix-signing-key";

  secretPath = name: config.age.secrets.${name}.path;

  # Shared preamble: root-only, umask, and a full scrub of every TF_* /
  # AWS_* variable the caller might have set. sudo's env_reset already
  # drops them; this is the belt to that braces, and it also covers a
  # direct root invocation outside sudo.
  #
  # `${!PREFIX@}` rather than `compgen -v`: writeShellApplication runs on
  # `pkgs.bash` (non-interactive), which is built WITHOUT progcomp — the
  # first draft used compgen and died with "compgen: command not found"
  # in the VM lane. Prefix expansion is plain parameter expansion, always
  # present, and expands to zero words (not an error) under `set -u` when
  # nothing matches.
  rootOnlyPreamble = name: usage: ''
    if [ "$(id -u)" -ne 0 ]; then
      echo "${name}: refusing to run as uid $(id -u) — this wrapper is root-only." >&2
      echo "${name}: use: sudo ${name} ${usage}" >&2
      exit 1
    fi

    umask 077

    for _v in "''${!TF_@}" "''${!AWS_@}"; do
      unset "$_v"
    done
  '';

  # The read-only GitHub credential for the mirror fetch, as a git
  # credential helper.
  #
  # A helper rather than `-c http.<url>.extraHeader=…` or a
  # GIT_CONFIG_VALUE_n export: the `-c` form puts the token in argv, where
  # anything that can read /proc sees it. Here argv carries only a store
  # path; the token itself is read inside the helper, by a child of the
  # root-only process, and never lands in a variable that outlives the
  # lookup.
  #
  # git only runs this when the server answers 401, and only for the URL
  # it was asked about — which is the pinned one.
  # Several token files may be configured (`remoteTokenFiles`): a
  # fine-grained PAT is bound to ONE resource owner, so while the repo moves
  # between owners the host holds one token per owner. Each file gets its
  # own helper and `mirror_sync` tries them in order, so a token the server
  # rejects (401/404) falls through to the next one; only when every
  # candidate failed does the gate refuse.
  tokenFiles =
    if cfg.remoteTokenFiles != [ ] then cfg.remoteTokenFiles
    else lib.optional (cfg.remoteTokenFile != null) cfg.remoteTokenFile;

  credentialHelperFor = file:
    pkgs.writeShellScript "klaffat-git-credential" (import ../../lib/script.nix ./klaffat-git-credential.sh {
      file = file;
      coreutils = pkgs.coreutils;
      file2 = lib.escapeShellArg file;
    });

  remoteCredentialHelpers = map credentialHelperFor tokenFiles;

  fetchHint =
    if tokenFiles == [ ]
    then "that repository is private and services.klaffatInfra.remoteTokenFile is null"
    else "the fetch needs the network and a valid read-only token in one of: ${lib.concatStringsSep ", " tokenFiles}";

  # The provenance gate, as shell functions shared by all four wrappers.
  # See "What provenance means here" in the header. Every refusal exits 2.
  #
  # Everything here addresses the mirror by `--git-dir`, never by `-C`:
  # git never discovers a repository from the cwd (the caller's cwd is
  # jonathan's), and the explicit form keeps working under
  # `safe.bareRepository = explicit` should root's git ever carry it.
  mirrorLib = name: ''
    gate_refuse() {
      echo "${name}: $1" >&2
      exit 2
    }

    # Refresh root's bare mirror of the pinned remote, or refuse. Every
    # branch head, pruned — so an explicit `klaffat-publish <rev>` can
    # name any commit the server has, and nothing the server does not.
    mirror_sync() {
      install -d -m 0700 "${stateDir}"
      if [ ! -d "${mirrorDir}" ]; then
        git init -q --bare "${mirrorDir}"
        chmod 0700 "${mirrorDir}"
        # nix resolves a flakeref through the repository's HEAD; root's
        # `git init` may leave that on an unborn `master`.
        git --git-dir="${mirrorDir}" symbolic-ref HEAD refs/heads/main
      fi
      # `-c credential.helper=` first EMPTIES the helper list, so the one
      # appended after it is the only helper that runs. One attempt per
      # configured token file, in order; with none configured, one
      # anonymous attempt.
      local helpers=( ${lib.escapeShellArgs remoteCredentialHelpers} ) helper fetched=0
      if [ "''${#helpers[@]}" -eq 0 ]; then helpers=( "" ); fi
      for helper in "''${helpers[@]}"; do
        local helper_args=( -c credential.helper= )
        if [ -n "$helper" ]; then helper_args+=( -c "credential.helper=$helper" ); fi
        if (
          cd "${stateDir}"
          export GIT_TERMINAL_PROMPT=0
          git --git-dir="${mirrorDir}" "''${helper_args[@]}" fetch --quiet --prune \
            "${cfg.repoRemoteUrl}" '+refs/heads/*:refs/heads/*'
        ); then
          fetched=1
          break
        fi
      done
      if [ "$fetched" -ne 1 ]; then
        echo "${name}: (${fetchHint})" >&2
        gate_refuse "could not fetch ${cfg.repoRemoteUrl} into the root-only mirror — refusing."
      fi
    }

    # main's tip in the mirror just refreshed, on stdout.
    mirror_main_tip() {
      local tip
      if ! tip="$(git --git-dir="${mirrorDir}" rev-parse --verify --quiet 'refs/heads/main^{commit}')"; then
        gate_refuse "${cfg.repoRemoteUrl} has no main branch — refusing."
      fi
      printf '%s\n' "$tip"
    }
  '';

  klaffat-infra = pkgs.writeShellApplication {
    name = "klaffat-infra";
    runtimeInputs = [ pkgs.opentofu pkgs.git pkgs.coreutils pkgs.gnutar pkgs.gawk ];
    text = import ../../lib/script.nix ./klaffat-infra.sh {
      rootOnlyPreamble = rootOnlyPreamble "klaffat-infra" "<tofu subcommand> [allowed args...]";
      mirrorLib = mirrorLib "klaffat-infra";
      plansDir = plansDir;
      repoRemoteUrl = cfg.repoRemoteUrl;
      secretPath = secretPath "klaffat-state-passphrase";
      secretPath_key_id = secretPath "klaffat-aws-access-key-id";
      secretPath_access_key = secretPath "klaffat-aws-secret-access-key";
      awsRegion = awsRegion;
      secretPath_hcloud_token = secretPath "klaffat-hcloud-token";
      secretPath_api_token = secretPath "klaffat-cloudflare-api-token";
      dataDir = dataDir;
      stateDir = stateDir;
      mirrorDir = mirrorDir;
      bucket = bucket;
    };
  };

  klaffat-infra-install = pkgs.writeShellApplication {
    name = "klaffat-infra-install";
    runtimeInputs = [ pkgs.openssh pkgs.coreutils config.nix.package pkgs.git ];
    text = import ../../lib/script.nix ./klaffat-infra-install.sh {
      rootOnlyPreamble = rootOnlyPreamble "klaffat-infra-install" "<ip>   (then type 'install <ip>' at the terminal to confirm)";
      mirrorLib = mirrorLib "klaffat-infra-install";
      repoRemoteUrl = cfg.repoRemoteUrl;
      mirrorDir = mirrorDir;
      secretPath = secretPath "klaffat-demo-host-key";
    };
  };

  klaffat-publish = pkgs.writeShellApplication {
    name = "klaffat-publish";
    runtimeInputs = [ config.nix.package pkgs.awscli2 pkgs.git pkgs.coreutils ];
    text = import ../../lib/script.nix ./klaffat-publish.sh {
      rootOnlyPreamble = rootOnlyPreamble "klaffat-publish" "[rev | --upload-signing-key]";
      mirrorLib = mirrorLib "klaffat-publish";
      secretPath = secretPath "klaffat-aws-access-key-id";
      secretPath_access_key = secretPath "klaffat-aws-secret-access-key";
      awsRegion = awsRegion;
      secretPath_signing_key = secretPath "klaffat-nix-signing-key";
      signingKeySecretId = signingKeySecretId;
      mirrorDir = mirrorDir;
      repoRemoteUrl = cfg.repoRemoteUrl;
      cacheUrl = cacheUrl;
    };
  };

  klaffat-iam-seed = pkgs.writeShellApplication {
    name = "klaffat-iam-seed";
    runtimeInputs = [
      pkgs.awscli2
      pkgs.git
      pkgs.jq
      pkgs.coreutils
      pkgs.gnutar
      pkgs.gawk
      pkgs.gnugrep
    ];
    text = import ../../lib/script.nix ./klaffat-iam-seed.sh {
      rootOnlyPreamble = rootOnlyPreamble "klaffat-iam-seed" "[--apply|--verify]";
      mirrorLib = mirrorLib "klaffat-iam-seed";
      iamSeedReportDir = iamSeedReportDir;
      repoRemoteUrl = cfg.repoRemoteUrl;
      stateDir = stateDir;
      mirrorDir = mirrorDir;
      secretPath = secretPath "klaffat-aws-access-key-id";
      secretPath_access_key = secretPath "klaffat-aws-secret-access-key";
      awsRegion = awsRegion;
      bash = pkgs.bash;
    };
  };

  # The command list the sudo rule and the command-scoped Defaults share.
  # Store paths pin the exact binaries; the /run/current-system spellings
  # are what `sudo klaffat-infra` actually resolves to through PATH and
  # sudo does not follow the symlink back to the store (see the comment on
  # security.sudo.extraRules below).
  installCommands = [
    "${klaffat-infra-install}/bin/klaffat-infra-install"
    "/run/current-system/sw/bin/klaffat-infra-install"
  ];
  sudoCommands = [
    "${klaffat-infra}/bin/klaffat-infra"
    "${klaffat-publish}/bin/klaffat-publish"
    "${klaffat-iam-seed}/bin/klaffat-iam-seed"
    "/run/current-system/sw/bin/klaffat-infra"
    "/run/current-system/sw/bin/klaffat-publish"
    "/run/current-system/sw/bin/klaffat-iam-seed"
  ] ++ installCommands;

  # Every secret here shares one shape: encrypted to dellan's host key,
  # decrypted by root at activation, unreadable by jonathan.
  rootSecret = file: {
    inherit file;
    owner = "root";
    group = "root";
    mode = "0400";
  };
in
{
  options.services.klaffatInfra = {
    enable = lib.mkEnableOption
      "the sudo-gated klaffat-infra OpenTofu wrapper and its root-only provisioning secrets";

    repoRemoteUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://github.com/klaffat/klaffat.git";
      description = ''
        The one URL root fetches the klaffat repository from, into its own
        bare mirror, before every privileged run. `main`'s tip in that
        mirror is what the wrappers build and apply.

        This must be a value only root can change, which is the whole
        reason it is a module option: a gate that read `origin` out of the
        founder's `.git/config` would be asking the agent where to look for
        the agent's own homework.

        The repository was renamed from `kablong` to `klaffat` on
        2026-09-05 and this default changed in the same commit; it moved
        to the `klaffat` organization in October 2026 (klaffat issue
        #168) and this default followed right after. Should it
        ever move again, change the two together — the wrappers refuse,
        loudly, when the fetch fails.
      '';
    };

    remoteTokenFiles = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "/run/agenix/klaffat-github-token-org" "/run/agenix/klaffat-github-token" ];
      description = ''
        Root-only token files tried IN ORDER by the mirror fetch; the first
        one the server accepts wins, and the gate refuses only when every
        file failed. A fine-grained token is bound to one resource owner,
        so list one token per owner while the repository moves between
        owners. When empty (the default), `remoteTokenFile` is used as a
        one-element list.
      '';
    };

    remoteTokenFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = config.age.secrets.klaffat-github-token.path;
      defaultText = lib.literalExpression "config.age.secrets.klaffat-github-token.path";
      description = ''
        Root-only file holding a GitHub token with read access to
        `repoRemoteUrl`, offered by a credential helper when the mirror
        fetch is asked to authenticate.

        The default is the eighth host-key-encrypted agenix secret,
        `klaffat-github-token`, which ships as a `REPLACE_ME` placeholder
        the founder replaces with a fine-grained token (this repository,
        Contents: read-only, nothing else). The klaffat repository is
        private, so until then — and with `null` here — the fetch fails
        and every wrapper refuses. The gate is fail-closed by construction
        and never falls back to local refs it cannot trust.

        Read access only. The token proves nothing and authorises nothing
        in this design: it is transport credentials for a question ("what
        is main?") whose answer comes from GitHub over TLS at a URL root
        pinned above.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # ── Secrets ─────────────────────────────────────────────────────────
    # `file`, not `rekeyFile`: these must NOT be encrypted to the
    # agenix-rekey master identity (jonathan's user key). See header.
    age.secrets = {
      klaffat-hcloud-token = rootSecret ../../secrets/klaffat-hcloud-token.age;
      klaffat-cloudflare-api-token = rootSecret ../../secrets/klaffat-cloudflare-api-token.age;
      klaffat-state-passphrase = rootSecret ../../secrets/klaffat-state-passphrase.age;
      klaffat-demo-host-key = rootSecret ../../secrets/klaffat-demo-host-key.age;

      # One AWS identity for everything the laptop does: the IAM user
      # `klaffat-laptop` (state bucket RW, cache bucket RW, and IAM/OIDC/
      # SecretsManager admin for the Terraform-managed resources). The demo
      # host gets its OWN read-only user; that credential never lands here.
      klaffat-aws-access-key-id = rootSecret ../../secrets/klaffat-aws-access-key-id.age;
      klaffat-aws-secret-access-key = rootSecret ../../secrets/klaffat-aws-secret-access-key.age;

      # Nix binary-cache signing key — a real key, generated root-side
      # inside the encrypting pipeline and never written in the clear.
      klaffat-nix-signing-key = rootSecret ../../secrets/klaffat-nix-signing-key.age;

      # The read-only GitHub token the mirror fetch authenticates with. Ships
      # as an encrypted `REPLACE_ME` placeholder; the founder edits the real
      # token in from secrets/ with
      # `sudo agenix -i /etc/ssh/ssh_host_ed25519_key -e klaffat-github-token.age`.
      # Until then GitHub answers 401 and every wrapper refuses — the
      # declared-but-unwired shape this replaced refused forever with no
      # secret to fill.
      klaffat-github-token = rootSecret ../../secrets/klaffat-github-token.age;
    };

    # The host key is the only identity that decrypts the above. dellan
    # already defaults to this via services.openssh.hostKeys, but the
    # feature VM overrides identityPaths to jonathan's user key, and an
    # implicit dependency on that default is exactly the kind of thing
    # that silently starts decrypting under the wrong principal.
    age.identityPaths = lib.mkDefault [ "/etc/ssh/ssh_host_ed25519_key" ];

    # ── State dir ───────────────────────────────────────────────────────
    # The mirror under it is created by the first privileged run.
    systemd.tmpfiles.rules = [
      "d ${stateDir} 0700 root root -"
      "d ${dataDir} 0700 root root -"
    ];

    # ── Wrappers on PATH ────────────────────────────────────────────────
    # On PATH system-wide so each short sudo command resolves; all refuse
    # outright unless euid is 0, so being on jonathan's PATH grants
    # nothing.
    environment.systemPackages = [
      klaffat-infra
      klaffat-infra-install
      klaffat-publish
      klaffat-iam-seed
    ];

    # ── sudo ────────────────────────────────────────────────────────────
    # No NOPASSWD, no SETENV. Emitted after the sudo module's own wheel rule
    # (mkOrder 600 in nixpkgs' security/sudo.nix), and sudoers is
    # last-match-wins, so these commands are password-gated even while
    # wheel is NOPASSWD.
    #
    # BOTH spellings of each wrapper are listed, and that is load-bearing.
    # sudo 1.9.17p2 matches a sudoers command against the path the user
    # actually invoked, WITHOUT resolving symlinks — measured, not
    # assumed: with only the store paths listed, `sudo klaffat-infra`
    # (which PATH resolves to /run/current-system/sw/bin/klaffat-infra, a
    # symlink into that very store path) fell through to the wheel rule
    # and RAN WITH NO PASSWORD. The lane now asserts both forms prompt,
    # so this cannot silently regress.
    security.sudo.extraRules = [
      {
        users = [ "jonathan" ];
        runAs = "root:root";
        commands = map (command: { inherit command; options = [ ]; }) sudoCommands;
      }
    ];

    # Command-scoped, not global: sudoers applies command Defaults after
    # the command is matched and before authentication, so the timestamp
    # rules bite for these commands only and no other sudo use on the
    # laptop changes behaviour.
    #
    # SSH_AUTH_SOCK survives env_reset for klaffat-infra-install ONLY: root
    # has no ssh key, the fresh server authorises the founder's, and the
    # founder's agent is where that key lives (header, "The install
    # wrapper's ssh identity"). Not SETENV — the founder cannot set
    # arbitrary variables; sudo passes this one through, for this command.
    security.sudo.extraConfig = ''
      Cmnd_Alias KLAFFAT_INFRA_CMNDS = ${lib.concatStringsSep ", " sudoCommands}
      Cmnd_Alias KLAFFAT_INSTALL_CMNDS = ${lib.concatStringsSep ", " installCommands}
      Defaults!KLAFFAT_INFRA_CMNDS timestamp_timeout=0
      Defaults!KLAFFAT_INFRA_CMNDS timestamp_type=tty
      Defaults!KLAFFAT_INSTALL_CMNDS env_keep += "SSH_AUTH_SOCK"
    '';
  };
}
