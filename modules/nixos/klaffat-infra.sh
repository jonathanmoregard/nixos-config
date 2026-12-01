@rootOnlyPreamble@
@mirrorLib@

# --- argv first, before anything expensive or credentialed.
#
# `exec tofu "$@"` used to pass ANY subcommand through. sudo's
# password prompt names the wrapper, never the subcommand, so
# `sudo klaffat-infra destroy` and `sudo klaffat-infra plan` are
# indistinguishable to the founder at the moment he types the
# password — and `tofu destroy` reads its own approval from STDIN,
# so `yes | sudo klaffat-infra destroy` needs exactly one password
# and takes the whole stack down.
#
# So: an explicit allowlist, and destruction confirmed at the
# TERMINAL, which no pipe can supply.
subcmd="${1-}"
case "$subcmd" in
  init|validate|plan|apply|refresh|show|output|providers|state|version|graph|import|taint|untaint|force-unlock|workspace|destroy)
    ;;
  "")
    echo "klaffat-infra: usage: sudo klaffat-infra <tofu subcommand> [allowed args...]" >&2
    exit 2
    ;;
  console)
    echo "klaffat-infra: 'console' is not offered — it evaluates any expression with the provisioning credentials bound, and nonsensitive(var.hcloud_token) prints one. Refusing." >&2
    exit 2
    ;;
  fmt)
    echo "klaffat-infra: 'fmt' is not offered — it rewrites files in a working directory this wrapper deletes on exit. Run 'tofu fmt' in the dev shell and commit the result. Refusing." >&2
    exit 2
    ;;
  *)
    echo "klaffat-infra: '$subcmd' is not an allowed OpenTofu subcommand — refusing." >&2
    echo "klaffat-infra: allowed: init validate plan apply refresh show output providers" >&2
    echo "klaffat-infra:          state version graph import taint untaint force-unlock" >&2
    echo "klaffat-infra:          workspace destroy" >&2
    echo "klaffat-infra: the arguments after the subcommand are allowlisted per verb too;" >&2
    echo "klaffat-infra: a refused one prints the forms that verb accepts." >&2
    exit 2
    ;;
esac

# --- argv AFTER the verb: an ALLOWLIST, per verb, token by token.
#
# `tofu "$@"` used to hand root's OpenTofu every argument after the
# verb, unread. Reproduced 2026-09-06 against the real generated
# wrapper: `plan -var github_repo=attacker/x` and
# `-var-file=<a file the founder's user can write>` both override the
# value the committed demo.auto.tfvars authored; `apply -auto-approve
# -var …` commits it and removes the approval prompt in the same
# breath; `state push <a founder-writable file>` is READ by root's
# tofu; `init -plugin-dir=<a founder-writable dir>` becomes the ONLY
# place root's tofu looks for provider binaries; and
# `init -from-module=<dir>` copies code from outside the verified
# commit into the working directory. In the real klaffat tree
# `github_repo` is the `sub` claim of the OIDC role that may read the
# NAR signing key, so one argv word repointed the trust policy of the
# role that signs what the demo host installs as root.
#
# A DENY-list of spellings was not an option: round 6 watched
# `-destroy=1` walk past four literal spellings of the same flag. So
# every token is matched against what THIS verb may take, and anything
# unrecognised refuses — here, BEFORE mirror_sync touches the network
# and before a single secret is read, so a refusal costs nothing and
# says nothing. ARGV refusals specifically — and no others — print no
# `main @` line, because they are the only ones that run before
# mirror_sync. Every refusal LATER in the run (destroy unconfirmed, a
# symlink in the commit, an extracted tree that differs) prints the
# provenance line first and then its own; see the
# `-detailed-exitcode` note below for the rule that covers both.
#
# Value flags are accepted ONLY as one token, `-name=value`. A value
# in its own argument (`-target ADDR`) cannot be checked against its
# flag without re-implementing OpenTofu's parser, so it is refused
# with a hint naming the `=` form. `--` is refused for the same
# reason: nothing after it could be checked.
#
# TF_CLI_ARGS / TF_CLI_ARGS_<verb> cannot smuggle flags around this:
# sudo's env_reset drops the caller's environment and the preamble
# above unsets every TF_* anyway.
#
# `-detailed-exitcode` is allowed on `plan`, and it makes tofu exit 2
# for "there are changes" — the same code every refusal uses. The rule
# stated here until round 8 ("a refusal never prints the `main @`
# line") was FALSE, and measured false on 2026-09-06: `plan -no-color
# -destroy` with no controlling terminal printed
# `<url> main @ <sha>` and THEN refused with exit 2, because the
# provenance line is printed before the destroy confirmation, the
# symlink check and the archive comparison. The true rule is about the
# COUNT of `klaffat-infra:` lines, not the presence of one:
#
#   A successful run prints exactly one `klaffat-infra:` line — the
#   provenance line `<url> main @ <sha>`. Every refusal prints at
#   least one more `klaffat-infra:` line naming what was refused, and
#   exits 2. So `plan -detailed-exitcode` exit 2 means "changes
#   present" only when the provenance line is the ONLY
#   `klaffat-infra:` line in the output; the presence of `main @`
#   proves nothing by itself.
#
# The lane pins both halves: exactly one such line after a successful
# plan, at least two (provenance included) after a refusal that
# happens past mirror_sync.
argv_bools=()
argv_values=()
argv_summary=""
case "$subcmd" in
  init)
    argv_bools=(-upgrade -reconfigure -migrate-state -input=false -lockfile=readonly)
    argv_summary="-upgrade -reconfigure -migrate-state -input=false -lockfile=readonly; no operands"
    ;;
  validate)
    argv_bools=(-json)
    argv_summary="-json; no operands"
    ;;
  plan)
    argv_bools=(-input=false -refresh-only -refresh=false -compact-warnings -detailed-exitcode -json)
    argv_values=(-target:ADDR -replace:ADDR -parallelism:N -lock-timeout:DUR -out:PLAN)
    argv_summary="-input=false -refresh-only -refresh=false -compact-warnings -detailed-exitcode -json -destroy[=BOOL] -target=ADDR -replace=ADDR -parallelism=N -lock-timeout=DUR -out=@plansDir@/NAME; no operands"
    ;;
  apply)
    argv_bools=(-auto-approve -input=false -refresh-only -refresh=false -compact-warnings -json)
    argv_values=(-target:ADDR -replace:ADDR -parallelism:N -lock-timeout:DUR)
    argv_summary="-auto-approve -input=false -refresh-only -refresh=false -compact-warnings -json -destroy[=BOOL] -target=ADDR -replace=ADDR -parallelism=N -lock-timeout=DUR; at most one operand, a saved plan under @plansDir@/"
    ;;
  refresh)
    argv_bools=(-input=false -compact-warnings)
    argv_values=(-target:ADDR -parallelism:N -lock-timeout:DUR)
    argv_summary="-input=false -compact-warnings -target=ADDR -parallelism=N -lock-timeout=DUR; no operands"
    ;;
  show)
    argv_bools=(-json)
    argv_summary="-json; at most one operand, a saved plan under @plansDir@/"
    ;;
  output)
    argv_bools=(-json -raw)
    argv_summary="-json -raw; at most one operand, an output NAME"
    ;;
  providers)
    argv_summary="no flags; at most one operand, and only 'lock'"
    ;;
  state)
    argv_bools=(-dry-run)
    argv_values=(-lock-timeout:DUR)
    argv_summary="list [ADDR...] | show ADDR | pull | rm ADDR... | mv ADDR ADDR; -dry-run and -lock-timeout=DUR on rm/mv only"
    ;;
  version)
    argv_bools=(-json)
    argv_summary="-json; no operands"
    ;;
  graph)
    argv_bools=(-draw-cycles)
    argv_values=(-type:NAME)
    argv_summary="-draw-cycles -type=NAME; no operands"
    ;;
  import)
    argv_bools=(-input=false)
    argv_values=(-lock-timeout:DUR)
    argv_summary="-input=false -lock-timeout=DUR; exactly two operands, ADDR and ID"
    ;;
  taint|untaint)
    argv_values=(-lock-timeout:DUR)
    argv_summary="-lock-timeout=DUR; exactly one operand, ADDR"
    ;;
  force-unlock)
    argv_bools=(-force)
    argv_summary="-force; exactly one operand, the LOCK_ID"
    ;;
  workspace)
    argv_summary="no flags; list | show | select NAME"
    ;;
  destroy)
    argv_bools=(-auto-approve -input=false -compact-warnings)
    argv_values=(-target:ADDR -parallelism:N -lock-timeout:DUR)
    argv_summary="-auto-approve -input=false -compact-warnings -target=ADDR -parallelism=N -lock-timeout=DUR; no operands"
    ;;
  *)
    argv_summary="nothing"
    ;;
esac

# Refusals name the verb's own forms first, then — once — the classes
# that are refused on EVERY verb, so the founder learns the rule
# rather than the symptom.
argv_refuse() {
  echo "klaffat-infra: $1" >&2
  echo "klaffat-infra: '$subcmd' accepts: $argv_summary" >&2
  echo "klaffat-infra: plus -help and -no-color, on every verb." >&2
  echo "klaffat-infra: refused on every verb, by design: -var, -var-file, -plugin-dir," >&2
  echo "klaffat-infra:   -backend-config, -backend=, -from-module, -state, -state-out," >&2
  echo "klaffat-infra:   -backup, -chdir, 'state push', 'state replace-provider'," >&2
  echo "klaffat-infra:   'workspace new|delete', 'providers mirror', '--', every path" >&2
  echo "klaffat-infra:   except a saved plan under @plansDir@/ (relative ones included)," >&2
  echo "klaffat-infra:   and two-token value forms such as '-target ADDR'." >&2
  echo "klaffat-infra:   Every variable comes from the committed *.auto.tfvars and from the" >&2
  echo "klaffat-infra:   TF_VAR_* this wrapper exports out of /run/agenix; providers come" >&2
  echo "klaffat-infra:   from the committed .terraform.lock.hcl; state comes from the" >&2
  echo "klaffat-infra:   committed backend. Nothing outside the verified commit is read." >&2
  exit 2
}

# The value shapes the contract names. ADDR is a resource address
# (`module.x.aws_instance.y["a"]`), so anything without whitespace.
#
# PLAN is the ONLY shape that admits a filesystem path, and it admits
# exactly @plansDir@/<name>: one root-only 0700 directory, one name
# segment starting with a letter, digit, `_` or `-` and continuing
# with those plus `.`. So `..`, `.`, dotfiles, a further `/`, a
# trailing `/`, whitespace and everything outside the directory are
# all refused by the same regex, with no realpath and no stat — see
# "Where plan files live" in the header for why lexical is enough.
# There is deliberately NO general `PATH` shape any more: the one it
# replaced tested for a leading slash, and round 8 reproduced root's
# tofu truncating /etc/ssh/ssh_host_ed25519_key through it. A shape
# that does not exist cannot be reused by the next flag.
argv_shape_ok() {
  case "$1" in
    ADDR) [[ "$2" =~ ^[^[:space:]]+$ ]] ;;
    N) [[ "$2" =~ ^[0-9]+$ ]] ;;
    DUR) [[ "$2" =~ ^[0-9]+(ms|s|m|h)$ ]] ;;
    NAME) [[ "$2" =~ ^[A-Za-z0-9_-]+$ ]] ;;
    LOCK_ID) [[ "$2" =~ ^[A-Za-z0-9-]+$ ]] ;;
    ID) [[ "$2" =~ ^[^-] ]] ;;
    PLAN) [[ "$2" =~ ^@plansDir@/[A-Za-z0-9_-][A-Za-z0-9._-]*$ ]] ;;
    *) false ;;
  esac
}

# Defined here, above the token loop, because BOTH users need it: the
# `-out=` value on `plan` and the single operand of `apply` and
# `show`. The generic value-shape refusal ("takes a value of the form
# PLAN") would name the shape and not the rule, and the rule is the
# part the founder has to learn.
argv_plan_path() {
  if ! argv_shape_ok PLAN "$1"; then
    argv_refuse "$1 is not a plan path. Saved plans live only in @plansDir@/<name> (name: letters, digits, '.', '_', '-'; no subdirectories) — root writes and reads plan files nowhere else."
  fi
}

argv_pos=()
argv_help=0
for _t in "${@:2}"; do
  if [ "$_t" = "--" ]; then
    argv_refuse "'--' is refused: nothing after it can be checked."
  fi
  case "$_t" in
    -help) argv_help=1; continue ;;
    -no-color) continue ;;
  esac
  # The destroy prefix rule from round 6, unchanged: any -destroy…
  # token counts as destruction and is confirmed at /dev/tty below.
  # It is a documented form of `plan` and `apply` and of nothing else.
  case "$_t" in
    -destroy*|--destroy*)
      if [ "$subcmd" = "plan" ] || [ "$subcmd" = "apply" ]; then
        continue
      fi
      argv_refuse "'$_t' is not an allowed argument to '$subcmd'."
      ;;
  esac
  case "$_t" in
    -*)
      _hit=0
      for _b in "${argv_bools[@]}"; do
        if [ "$_t" = "$_b" ]; then
          _hit=1
          break
        fi
      done
      if [ "$_hit" -eq 0 ]; then
        _name="${_t%%=*}"
        _val="${_t#*=}"
        for _v in "${argv_values[@]}"; do
          _vname="${_v%%:*}"
          _vshape="${_v#*:}"
          if [ "$_name" != "$_vname" ]; then
            continue
          fi
          if [ "$_name" = "$_t" ]; then
            argv_refuse "$_name needs its value in the SAME token: write $_name=<$_vshape>. A value in its own argument cannot be checked against its flag."
          fi
          if [ "$_vshape" = PLAN ]; then
            # Refuses with the plans-directory rule rather than with
            # the shape's name.
            argv_plan_path "$_val"
            _hit=1
          elif argv_shape_ok "$_vshape" "$_val"; then
            _hit=1
          else
            argv_refuse "$_name takes a value of the form $_vshape, and $_val is not one."
          fi
          break
        done
      fi
      if [ "$_hit" -eq 0 ]; then
        argv_refuse "'$_t' is not an allowed argument to '$subcmd'."
      fi
      ;;
    *)
      argv_pos+=("$_t")
      ;;
  esac
done

# Operands. `-help` short-circuits OpenTofu's own parsing, so it also
# waives the MINIMUM operand counts here (never the maximums, never a
# refusal by name, never a shape).
_np="${#argv_pos[@]}"
_p1=""
_p2=""
if [ "$_np" -ge 1 ]; then _p1="${argv_pos[0]}"; fi
if [ "$_np" -ge 2 ]; then _p2="${argv_pos[1]}"; fi
argv_arity=1
if [ "$argv_help" -eq 1 ] && [ "$_np" -eq 0 ]; then
  argv_arity=0
fi

argv_check_addrs() {
  local _i="$1"
  local _a
  while [ "$_i" -lt "$_np" ]; do
    _a="${argv_pos[$_i]}"
    if ! argv_shape_ok ADDR "$_a"; then
      argv_refuse "$_a is not a resource address."
    fi
    _i=$(( _i + 1 ))
  done
}

case "$subcmd" in
  init|validate|plan|refresh|version|graph|destroy)
    if [ "$_np" -ne 0 ]; then
      argv_refuse "'$subcmd' takes no operands, and $_p1 is one."
    fi
    ;;
  apply|show)
    if [ "$_np" -gt 1 ]; then
      argv_refuse "'$subcmd' takes at most one operand, a saved plan under @plansDir@/."
    fi
    if [ "$_np" -eq 1 ]; then
      argv_plan_path "$_p1"
    fi
    ;;
  output)
    if [ "$_np" -gt 1 ]; then
      argv_refuse "'output' takes at most one operand, an output NAME."
    fi
    if [ "$_np" -eq 1 ] && ! argv_shape_ok NAME "$_p1"; then
      argv_refuse "$_p1 is not an output name."
    fi
    ;;
  providers)
    if [ "$_np" -ge 1 ] && [ "$_p1" != "lock" ]; then
      argv_refuse "'providers $_p1' is not offered — 'providers' and 'providers lock' are. 'providers mirror' writes a provider directory the CALLER names, and 'providers schema' is not needed here."
    fi
    if [ "$_np" -gt 1 ]; then
      argv_refuse "'providers lock' takes no further operand."
    fi
    ;;
  state)
    if [ "$_np" -eq 0 ]; then
      if [ "$argv_arity" -eq 1 ]; then
        argv_refuse "'state' needs one of: list, show, pull, rm, mv."
      fi
    else
      # The refusal BY NAME comes first, so `state push -dry-run …`
      # is answered with the reason that matters rather than with a
      # complaint about the flag.
      #
      # No literal "OpenTofu" in any refusal text: the lane proves a
      # refusal never reached tofu by asserting that word is absent
      # from the output, and a message that says it would make the
      # assertion green for the wrong reason.
      case "$_p1" in
        push|replace-provider)
          argv_refuse "'state $_p1' is refused by design: it makes root's tofu read a file the CALLER names and write it over the encrypted remote state."
          ;;
      esac
      # -dry-run and -lock-timeout mean nothing to the read-only
      # state verbs; accepting them there would be a silent no-op.
      if [ "$_p1" != "rm" ] && [ "$_p1" != "mv" ]; then
        for _t in "${@:2}"; do
          case "$_t" in
            -dry-run|-lock-timeout=*)
              argv_refuse "$_t applies only to 'state rm' and 'state mv'."
              ;;
          esac
        done
      fi
      case "$_p1" in
        list)
          argv_check_addrs 1
          ;;
        show)
          if [ "$_np" -ne 2 ]; then
            argv_refuse "'state show' takes exactly one resource address."
          fi
          argv_check_addrs 1
          ;;
        pull)
          if [ "$_np" -ne 1 ]; then
            argv_refuse "'state pull' takes no operand."
          fi
          ;;
        rm)
          if [ "$_np" -lt 2 ]; then
            argv_refuse "'state rm' takes at least one resource address."
          fi
          argv_check_addrs 1
          ;;
        mv)
          if [ "$_np" -ne 3 ]; then
            argv_refuse "'state mv' takes exactly two resource addresses."
          fi
          argv_check_addrs 1
          ;;
        *)
          argv_refuse "'state $_p1' is not offered — allowed: list, show, pull, rm, mv."
          ;;
      esac
    fi
    ;;
  import)
    if [ "$argv_arity" -eq 1 ]; then
      if [ "$_np" -ne 2 ]; then
        argv_refuse "'import' takes exactly two operands: ADDR then ID."
      fi
      if ! argv_shape_ok ADDR "$_p1"; then
        argv_refuse "$_p1 is not a resource address."
      fi
      if ! argv_shape_ok ID "$_p2"; then
        argv_refuse "$_p2 is not an import id."
      fi
    fi
    ;;
  taint|untaint)
    if [ "$argv_arity" -eq 1 ]; then
      if [ "$_np" -ne 1 ]; then
        argv_refuse "'$subcmd' takes exactly one resource address."
      fi
      if ! argv_shape_ok ADDR "$_p1"; then
        argv_refuse "$_p1 is not a resource address."
      fi
    fi
    ;;
  force-unlock)
    if [ "$argv_arity" -eq 1 ]; then
      if [ "$_np" -ne 1 ]; then
        argv_refuse "'force-unlock' takes exactly one operand, the LOCK_ID tofu printed."
      fi
      if ! argv_shape_ok LOCK_ID "$_p1"; then
        argv_refuse "$_p1 is not a lock id."
      fi
    fi
    ;;
  workspace)
    if [ "$_np" -eq 0 ]; then
      if [ "$argv_arity" -eq 1 ]; then
        argv_refuse "'workspace' needs one of: list, show, select NAME."
      fi
    else
      case "$_p1" in
        new|delete)
          argv_refuse "'workspace $_p1' is not offered: this design has exactly one workspace, the one the committed backend names."
          ;;
        list|show)
          if [ "$_np" -ne 1 ]; then
            argv_refuse "'workspace $_p1' takes no further operand."
          fi
          ;;
        select)
          if [ "$_np" -ne 2 ]; then
            argv_refuse "'workspace select' takes exactly one workspace NAME."
          fi
          if ! argv_shape_ok NAME "$_p2"; then
            argv_refuse "$_p2 is not a workspace name."
          fi
          ;;
        *)
          argv_refuse "'workspace $_p1' is not offered — allowed: list, show, select NAME."
          ;;
      esac
    fi
    ;;
  *)
    ;;
esac

# Which credentials this verb gets — see "Which credentials each
# OpenTofu verb sees" in the header. Decided by what the verb can
# DO: only verbs that instantiate providers see the provider tokens;
# only verbs that touch state see the state credentials.
provider_creds=0
state_creds=0
case "$subcmd" in
  plan|apply|refresh|import|destroy)
    provider_creds=1
    state_creds=1
    ;;
  init|taint|untaint|force-unlock|show|output|state|graph|workspace|providers)
    state_creds=1
    ;;
  *)
    ;;
esac

# `apply -destroy` IS `destroy`; the flag has to count as one — in
# EVERY spelling. Matched by prefix, not by a list of values: Go's
# strconv.ParseBool takes 1/t/T/True/TRUE as well as true, and
# `apply -destroy=1 -auto-approve` walked straight past the list this
# used to be. `-destroy=false` is caught too and merely asks for a
# phrase. (`apply <saved-destroy-plan>` cannot be recognised from
# argv — the plan file has to be read to know. `plan -out` +
# `apply <file>` is not a path this wrapper offers a shortcut for, and
# the founder who saved the plan is the one applying it. Note the
# working directory is a fresh archive every run, so a plan file only
# survives to the next invocation by being saved under @plansDir@,
# which is the one place `-out=` may name.)
destroying=0
if [ "$subcmd" = "destroy" ]; then
  destroying=1
fi
for _a in "$@"; do
  case "$_a" in
    -destroy*|--destroy*) destroying=1 ;;
    *) ;;
  esac
done

# --- provenance: refresh root's mirror from the pinned remote and
#     take main's tip from THERE. No local checkout is consulted, so
#     there is nothing local to refuse on: see the module header.
mirror_sync
rev="$(mirror_main_tip)"
echo "klaffat-infra: @repoRemoteUrl@ main @ $rev" >&2

# --- destruction needs a second, deliberate gesture.
#
# Read from /dev/tty, NOT stdin: `yes | sudo klaffat-infra destroy`
# feeds stdin, and the whole point is that a pipe cannot answer
# this. No controlling terminal means no confirmation is possible,
# so the run is refused.
if [ "$destroying" -eq 1 ]; then
  if ! { exec 3<>/dev/tty; } 2>/dev/null; then
    gate_refuse "'$subcmd' destroys the Klaffat stack and there is no terminal to confirm at — refusing."
  fi
  {
    echo
    echo "klaffat-infra: '$subcmd' DESTROYS the Klaffat demo stack (servers, DNS, state)."
    echo "klaffat-infra: at @repoRemoteUrl@ main @ $rev"
    printf "klaffat-infra: type exactly 'destroy klaffat' to proceed: "
  } >&3
  IFS= read -r _confirm <&3 || _confirm=""
  exec 3>&-
  if [ "$_confirm" != "destroy klaffat" ]; then
    gate_refuse "destroy not confirmed — refusing."
  fi
fi

# --- secrets: read from /run/agenix (0400 root) into this process
#     only, and only the ones this verb is entitled to. Nothing is
#     written back to disk and nothing is echoed.
require_secret() {
  if [ ! -r "$1" ]; then
    echo "klaffat-infra: cannot read $1 — is the agenix secret provisioned?" >&2
    exit 3
  fi
}
if [ "$state_creds" -eq 1 ]; then
  require_secret "@secretPath@"
  require_secret "@secretPath_key_id@"
  require_secret "@secretPath_access_key@"
  TF_VAR_state_passphrase="$(< "@secretPath@")"
  AWS_ACCESS_KEY_ID="$(< "@secretPath_key_id@")"
  AWS_SECRET_ACCESS_KEY="$(< "@secretPath_access_key@")"
  export TF_VAR_state_passphrase AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
  export AWS_DEFAULT_REGION="@awsRegion@"
fi
if [ "$provider_creds" -eq 1 ]; then
  require_secret "@secretPath_hcloud_token@"
  require_secret "@secretPath_api_token@"
  TF_VAR_hcloud_token="$(< "@secretPath_hcloud_token@")"
  TF_VAR_cloudflare_api_token="$(< "@secretPath_api_token@")"
  export TF_VAR_hcloud_token TF_VAR_cloudflare_api_token
fi

# --- environment. TF_IN_AUTOMATION is deliberately NOT set: its only
#     effect is to suppress the "next step" hints, and this is an
#     interactive, founder-driven tool.
#
#     TF_INPUT=0 refuses VARIABLE prompts — every credential arrives
#     from /run/agenix, so a terminal prompt for one means something
#     is misconfigured and should fail rather than be typed around.
#     It does NOT suppress the apply approval: verified against
#     opentofu 1.12.5, `TF_INPUT=0 tofu apply` still asks "Do you
#     want to perform these actions?" and errors on EOF. So
#     `sudo klaffat-infra apply` remains a real yes/no prompt.
export TF_DATA_DIR="@dataDir@"
export TF_INPUT=0
# @plansDir@ is created here, 0700 root, for the same reason the
# other two are: a `plan -out=` naming a file in it must find the
# directory. It is the only place `-out=`, `apply <plan>` and
# `show <plan>` may name, and the wrapper never empties it.
install -d -m 0700 "@stateDir@" "@dataDir@" "@plansDir@"

# --- run against an ARCHIVE of the verified commit, in a fresh
#     root-only directory that the trap removes. `git archive` from
#     root's own mirror: committed content only, root's own
#     attributes and config, no hooks, no working-tree metadata. The
#     committed .terraform.lock.hcl is what `init` verifies against;
#     anything OpenTofu writes into the working directory — a
#     re-locked lock file, say — dies with it, deliberately. (A plan
#     cannot land here: `-out=` may only name @plansDir@/<name>.)
#
#     The WHOLE deploy/ tree, not deploy/terraform: hetzner.tf reads
#     `file("${path.module}/../cloudflare-ips.json")`, and archiving
#     the terraform directory alone made every validate/plan/apply die
#     on that file (reproduced against the real repo). deploy/ is the
#     provisioning surface; a reference outside it fails loudly here.
archive_paths="deploy"
work="$(mktemp -d "@stateDir@/infra-XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT

# Regular files only. A committed symlink would make root's tofu
# read — or, at deploy/terraform itself, run inside — whatever it
# points at; a submodule is a tree the mirror does not hold. Both
# are refused before anything is extracted.
if git --git-dir="@mirrorDir@" ls-tree -r "$rev" -- "$archive_paths" \
     | awk '$1 != "100644" && $1 != "100755" { found = 1 } END { exit !found }'; then
  gate_refuse "commit $rev has a symlink or submodule under $archive_paths — refusing."
fi
if ! git --git-dir="@mirrorDir@" archive --format=tar "$rev" -- "$archive_paths" \
     | tar -x -C "$work"; then
  gate_refuse "commit $rev has no $archive_paths to extract — refusing."
fi

# What tofu will read must be, byte for byte, what the commit holds.
# `git archive` honours a committed .gitattributes, and FIVE attribute
# classes change what lands on disk: export-ignore drops a file,
# export-subst rewrites `$Format:…$`, `text`/`eol` rewrite line
# endings, `ident` substitutes the blob sha, and `filter` runs a
# smudge command. Hash every extracted path in tree order and compare
# with the tree's own blob ids; a missing file fails hash-object, a
# rewritten one fails the compare.
#
# `--no-filters` is load-bearing: without it hash-object is entitled
# to apply the INVERSE (clean) conversion, which would re-normalise a
# file `git archive` had just mangled and hand back the original blob
# sha — a check that passes while the bytes on disk differ. Measured
# with git 2.55.0 on 2026-09-06, in a scratch bare repo with
# `deploy/.gitattributes` = `* text=auto eol=crlf`: `git archive`
# DID write CRLF, and hash-object with `--git-dir` pointing at the
# bare mirror applied no conversion either way (identical shas with
# and without `--no-filters`), so the refusal fired. `--no-filters`
# states the intent rather than relying on that: the comparison is of
# raw bytes to blob, whatever git's future work-tree bookkeeping
# decides the cwd is.
#
# The real klaffat tree has no .gitattributes at all (checked
# 2026-09-06: `git ls-files | grep -i gitattributes` is empty), so no
# committed attribute is standing between the founder and a run
# today; this is the check that keeps it that way.
expected_shas="$(git --git-dir="@mirrorDir@" ls-tree -r "$rev" -- "$archive_paths" | awk '{ print $3 }')"
if ! actual_shas="$(git --git-dir="@mirrorDir@" ls-tree -r --name-only "$rev" -- "$archive_paths" \
       | (cd "$work" && git --git-dir="@mirrorDir@" hash-object --no-filters --stdin-paths))" \
   || [ "$expected_shas" != "$actual_shas" ]; then
  echo "klaffat-infra: a committed .gitattributes under $archive_paths can do this: export-ignore drops a file, export-subst and ident rewrite one, text/eol rewrite line endings, filter runs a smudge command." >&2
  gate_refuse "the extracted tree differs from commit $rev — refusing."
fi
if [ ! -d "$work/deploy/terraform" ]; then
  gate_refuse "commit $rev has no deploy/terraform — refusing."
fi
cd "$work/deploy/terraform"

# No post-apply snapshot step: S3 bucket versioning on
# @bucket@ IS the state history, so every apply already leaves a
# restorable prior version behind with nothing for this wrapper to
# do (and nothing for it to get wrong on the way).
#
# No `exec`: the EXIT trap above must still fire to remove $work.
rc=0
tofu "$@" || rc=$?
exit "$rc"
