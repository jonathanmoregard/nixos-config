@rootOnlyPreamble@
@mirrorLib@

# Every AWS call below (and `nix copy`'s S3 store) authenticates with
# the laptop IAM user, read straight out of /run/agenix.
awsCreds() {
  for _s in \
    "@secretPath@" \
    "@secretPath_access_key@"; do
    if [ ! -r "$_s" ]; then
      echo "klaffat-publish: cannot read $_s — is the agenix secret provisioned?" >&2
      exit 3
    fi
  done
  AWS_ACCESS_KEY_ID="$(< "@secretPath@")"
  AWS_SECRET_ACCESS_KEY="$(< "@secretPath_access_key@")"
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
  export AWS_DEFAULT_REGION="@awsRegion@"
}

signingPublicKey() {
  nix --extra-experimental-features 'nix-command flakes' \
    key convert-secret-to-public < "@secretPath_signing_key@"
}

if [ ! -r "@secretPath_signing_key@" ]; then
  echo "klaffat-publish: cannot read @secretPath_signing_key@ — is the agenix secret provisioned?" >&2
  exit 3
fi

# --- --upload-signing-key: hand the SAME key to GitHub Actions.
#
# Terraform creates the Secrets Manager secret but deliberately never
# holds its value (that would put the signing key in tofu state).
# This mode is the one path that writes it, from the root-only agenix
# copy, behind the same sudo password. `file://` makes awscli read the
# value from the file rather than taking it on the command line, so
# the key never appears in argv or in the process table.
if [ "${1-}" = "--upload-signing-key" ]; then
  if [ "$#" -ne 1 ]; then
    echo "klaffat-publish: --upload-signing-key takes no other arguments." >&2
    exit 2
  fi
  awsCreds
  aws secretsmanager put-secret-value \
    --secret-id "@signingKeySecretId@" \
    --secret-string "file://@secretPath_signing_key@" \
    --output text --query VersionId
  echo
  echo "klaffat-publish: signing key uploaded to Secrets Manager @signingKeySecretId@ (@awsRegion@)"
  printf '  public key: '
  signingPublicKey
  exit 0
fi

if [ "$#" -gt 1 ]; then
  echo "klaffat-publish: usage: sudo klaffat-publish [rev | --upload-signing-key]" >&2
  exit 2
fi

# --- which commit. The DEFAULT is main's tip AS THE SERVER REPORTS
#     IT: the local `main` was once the default, and the agent writes
#     that ref freely — `sudo klaffat-publish` with no argument would
#     sign and push a closure nothing had reviewed while the host kept
#     asking for a different one.
#
#     An explicit rev stays explicit — naming a commit is a
#     deliberate act by the founder (bisecting a bad deploy,
#     publishing a hotfix before it merges) — but it has to be a
#     commit the SERVER has, on any branch. The mirror holds exactly
#     those, so a purely local commit is refused rather than
#     resolved.
mirror_sync
if [ "$#" -eq 1 ]; then
  target="$1"
  if ! rev="$(git --git-dir="@mirrorDir@" rev-parse --verify --quiet --end-of-options "$target^{commit}")"; then
    echo "klaffat-publish: '$target' is not a commit on any branch of @repoRemoteUrl@ — refusing." >&2
    echo "klaffat-publish: push it first; only what the server has can be published." >&2
    exit 2
  fi
  # Resolving proves the OBJECT is in the mirror; `fetch --prune`
  # drops refs, not objects, so a force-pushed or deleted branch's
  # commits linger until gc. Publishable means reachable from a
  # branch the server has NOW.
  if [ -z "$(git --git-dir="@mirrorDir@" for-each-ref --contains "$rev" refs/heads)" ]; then
    echo "klaffat-publish: '$target' ($rev) is not reachable from any current branch of @repoRemoteUrl@ — refusing." >&2
    echo "klaffat-publish: a force-pushed or deleted branch leaves its objects in the mirror; only what a live branch reaches can be published." >&2
    exit 2
  fi
else
  rev="$(mirror_main_tip)"
fi

awsCreds

# --- Build the exact commit out of root's mirror. `git+file://…?rev=`
#     names the commit and nothing else: nothing is checked out (the
#     previous design checked a worktree out of the founder's repo, and
#     that ran the repo's post-checkout hook and smudge filters as
#     root), and nothing is written into the founder's .git.
echo "klaffat-publish: building klaffat-demo from $rev" >&2
echo "klaffat-publish: source @repoRemoteUrl@, via the root-only mirror @mirrorDir@" >&2
flakeref="git+file://@mirrorDir@?rev=$rev&allRefs=1"
out="$(nix --extra-experimental-features 'nix-command flakes' build \
  --no-link --print-out-paths \
  "$flakeref#nixosConfigurations.klaffat-demo.config.system.build.toplevel")"
echo "klaffat-publish: built $out" >&2

# --- Sign the whole closure with the root-only key. `nix store sign`
#     reads the key client-side, so /run/agenix stays 0400 root.
nix --extra-experimental-features 'nix-command flakes' store sign \
  --key-file "@secretPath_signing_key@" \
  --recursive "$out"
echo "klaffat-publish: signed closure of $out" >&2

# --- Push to the S3-backed binary cache.
#
# Nix's S3 store takes its settings as URL QUERY PARAMETERS; `region`
# is the documented one (verified against `nix help-stores` on nix
# 2.34, which lists region/endpoint/scheme/addressing-style/profile).
# Credentials come from the standard AWS env vars set by awsCreds.
nix --extra-experimental-features 'nix-command flakes' copy \
  --to '@cacheUrl@' "$out"

echo
echo "klaffat-publish: published"
echo "  revision:   $rev"
echo "  store path: $out"
echo "  cache:      @cacheUrl@"
printf '  public key: '
signingPublicKey
echo
echo "  Put that public key in the klaffat host's nix.settings.trusted-public-keys."
