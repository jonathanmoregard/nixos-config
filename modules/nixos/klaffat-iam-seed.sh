@rootOnlyPreamble@
@mirrorLib@

case "$#:${1-}" in
  0:|1:--apply|1:--verify)
    ;;
  *)
    echo "klaffat-iam-seed: usage: sudo klaffat-iam-seed [--apply|--verify]" >&2
    exit 2
    ;;
esac

publish_report=0
report="@iamSeedReportDir@/report.env"
if [ "$#" -eq 1 ]; then
  publish_report=1
  install -d -o root -g root -m 0755 "@iamSeedReportDir@"
  rm -f -- "$report"
fi

mirror_sync
rev="$(mirror_main_tip)"
echo "klaffat-iam-seed: @repoRemoteUrl@ main @ $rev" >&2

archive_paths=(deploy/iam deploy/scripts/seed-aws-ci-identities.sh)
work="$(mktemp -d "@stateDir@/iam-seed-XXXXXXXX")"
report_tmp=""
trap 'rm -rf -- "$work"; [ -z "$report_tmp" ] || rm -f -- "$report_tmp"' EXIT

if git --git-dir="@mirrorDir@" ls-tree -r "$rev" -- "${archive_paths[@]}" \
     | awk '$1 != "100644" && $1 != "100755" { found = 1 } END { exit !found }'; then
  gate_refuse "commit $rev has a symlink or submodule under the IAM seed paths — refusing."
fi
if ! git --git-dir="@mirrorDir@" archive --format=tar "$rev" -- "${archive_paths[@]}" \
     | tar -x -C "$work"; then
  gate_refuse "commit $rev does not contain the IAM seed paths — refusing."
fi

expected_shas="$(git --git-dir="@mirrorDir@" ls-tree -r "$rev" -- "${archive_paths[@]}" | awk '{ print $3 }')"
if ! actual_shas="$(git --git-dir="@mirrorDir@" ls-tree -r --name-only "$rev" -- "${archive_paths[@]}" \
       | (cd "$work" && git --git-dir="@mirrorDir@" hash-object --no-filters --stdin-paths))" \
   || [ "$expected_shas" != "$actual_shas" ]; then
  gate_refuse "the extracted IAM seed tree differs from commit $rev — refusing."
fi
if [ ! -d "$work/deploy/iam" ] \
   || [ ! -f "$work/deploy/scripts/seed-aws-ci-identities.sh" ]; then
  gate_refuse "commit $rev has no complete IAM seed tree — refusing."
fi

for _s in \
  "@secretPath@" \
  "@secretPath_access_key@"; do
  if [ ! -r "$_s" ]; then
    echo "klaffat-iam-seed: cannot read $_s — is the agenix secret provisioned?" >&2
    exit 3
  fi
done
AWS_ACCESS_KEY_ID="$(< "@secretPath@")"
AWS_SECRET_ACCESS_KEY="$(< "@secretPath_access_key@")"
export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
export AWS_DEFAULT_REGION="@awsRegion@"

seed_stdout="$work/seed.stdout"
seed_stderr="$work/seed.stderr"
rc=0
@bash@/bin/bash "$work/deploy/scripts/seed-aws-ci-identities.sh" "$@" \
  > "$seed_stdout" 2> "$seed_stderr" || rc=$?
if [ "$rc" -ne 0 ]; then
  # The fetched script is untrusted for display purposes: even an error
  # line can contain credentials. Match known fixed phrases locally and
  # print only a wrapper-owned classification.
  if grep -Eq '^seed: (caller account is missing or malformed)$|when calling the GetCallerIdentity operation' "$seed_stderr"; then
    failure_stage="AWS caller identity validation"
  elif grep -Eq '^seed: signing-secret metadata does not match expected account, region, and name$|when calling the DescribeSecret operation' "$seed_stderr"; then
    failure_stage="signing secret metadata validation"
  elif grep -Eq '^seed: invalid JSON:|^seed: (aws|jq|cmp|sha256sum) is required$' "$seed_stderr"; then
    failure_stage="seed input validation"
  elif grep -Eq '^seed: (GitHub OIDC provider|cannot read back GitHub OIDC)|^seed: drift: create GitHub OIDC provider$|when calling the (Get|Create)OpenIDConnectProvider operation' "$seed_stderr"; then
    failure_stage="GitHub OIDC provider validation"
  elif grep -Eq '^seed: (managed policy|permissions boundary)|^seed: drift: (create|replace) permissions boundary |when calling the (GetPolicy|GetPolicyVersion|ListPolicyVersions|DeletePolicyVersion|CreatePolicy|CreatePolicyVersion) operation' "$seed_stderr"; then
    failure_stage="IAM permissions boundary validation"
  elif grep -Fq 'when calling the GetRole operation' "$seed_stderr"; then
    failure_stage="IAM role lookup (GetRole)"
  elif grep -Fq 'when calling the CreateRole operation' "$seed_stderr"; then
    failure_stage="IAM role creation (CreateRole)"
  elif grep -Fq 'when calling the PutRolePermissionsBoundary operation' "$seed_stderr"; then
    failure_stage="IAM role permissions boundary update (PutRolePermissionsBoundary)"
  elif grep -Fq 'when calling the UpdateAssumeRolePolicy operation' "$seed_stderr"; then
    failure_stage="IAM role trust policy update (UpdateAssumeRolePolicy)"
  elif grep -Eq '^seed: (cannot read back role policy|role policy readback mismatch:)|^seed: drift: replace inline policy klaffat-github-(iam|publish|infra)/|when calling the (GetRolePolicy|PutRolePolicy) operation' "$seed_stderr"; then
    failure_stage="IAM role policy validation"
  elif grep -Eq '^seed: (role metadata mismatch:|role is absent after convergence:|cannot read back role trust:|role trust readback mismatch:)|^seed: drift: (set permissions boundary on role |create dormant role |replace OIDC trust for role )|when calling the (GetRole|CreateRole|PutRolePermissionsBoundary|UpdateAssumeRolePolicy) operation' "$seed_stderr"; then
    failure_stage="IAM role validation"
  elif grep -Eq '^seed: (cannot read back user policy|user policy readback mismatch:)|^seed: drift: replace inline policy klaffat-nix-cache-host-reader/|when calling the (GetUserPolicy|PutUserPolicy) operation' "$seed_stderr"; then
    failure_stage="IAM user policy validation"
  elif grep -Eq '^seed: user metadata mismatch:|^seed: drift: (set permissions boundary on user |create user )|when calling the (GetUser|CreateUser|PutUserPermissionsBoundary) operation' "$seed_stderr"; then
    failure_stage="IAM user validation"
  else
    failure_stage="unclassified seed execution"
  fi
  echo "klaffat-iam-seed: seed failed during $failure_stage (exit $rc); child output withheld." >&2
  exit "$rc"
fi

if [ "$publish_report" -eq 1 ]; then
  mapfile -t iam_lines < <(grep '^KLAFFAT_IAM_ROLE_ARN=' "$seed_stdout")
  if [ "${#iam_lines[@]}" -ne 1 ]; then
    gate_refuse "successful seed output has no unique expected IAM role ARN — refusing to publish report."
  fi
  if [[ "${iam_lines[0]#*=}" =~ ^arn:aws:iam::([0-9]{12}):role/klaffat-github-iam$ ]]; then
    account="${BASH_REMATCH[1]}"
  else
    gate_refuse "successful seed output has no expected IAM role ARN — refusing to publish report."
  fi
  infra="KLAFFAT_INFRA_ROLE_ARN=arn:aws:iam::$account:role/klaffat-github-infra"
  publish="KLAFFAT_PUBLISH_ROLE_ARN=arn:aws:iam::$account:role/klaffat-github-publish"
  if [ "$(grep -Fxc "$infra" "$seed_stdout")" -ne 1 ] \
     || [ "$(grep -Fxc "$publish" "$seed_stdout")" -ne 1 ]; then
    gate_refuse "successful seed output has incomplete or inconsistent role ARNs — refusing to publish report."
  fi

  report_tmp="$(mktemp "@iamSeedReportDir@/report.env.XXXXXXXX")"
  {
    printf 'KLAFFAT_IAM_SEED_REV=%s\n' "$rev"
    printf '%s\n' "${iam_lines[0]}" "$infra" "$publish"
  } > "$report_tmp"
  chmod 0644 "$report_tmp"
  mv -f -- "$report_tmp" "$report"
  report_tmp=""
  echo "klaffat-iam-seed: nonsecret report written to $report" >&2
fi

exit 0
