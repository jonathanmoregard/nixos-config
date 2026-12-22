# secrets-no-dead-credentials: eval-time guard against declaring, as an
# agenix secret, a credential whose real home is elsewhere. Such a copy is a
# snapshot of a value that moves: its owner rotates it (TickTick's OAuth
# client rewrites ~/.config/todo/env on refresh; gh-token.service mints the
# GitHub App host token), and the two drift apart silently.
#
# An eval check, not a VM assertion: the test VM has no host key, so
# "absent from /run/agenix" would pass there for the wrong reason.
#
# Add an entry only for a credential that lives elsewhere, naming where.
#
# Run: nix build .#checks.x86_64-linux.secrets-no-dead-credentials -L
{ pkgs, declaredSecrets }:

let
  # name -> where the real credential lives, quoted verbatim in the failure.
  deadCredentials = {
    github-readonly-pat =
      "the GitHub App host token (~/.cache/gh-tokens/host/token), minted and "
      + "rotated by gh-token.service; consume it through the gh wrapper "
      + "rather than copying a token into agenix";
    ticktick-api-token =
      "~/.config/todo/env (TICKTICK_ACCESS_TOKEN), rewritten on refresh by "
      + "~/.claude/todo/backends/ticktick.py; read it from there";
  };

  offenders = builtins.filter
    (name: builtins.elem name declaredSecrets)
    (builtins.attrNames deadCredentials);

  report = builtins.concatStringsSep "\n" (builtins.map
    (name: "  - ${name}: lives at ${deadCredentials.${name}}")
    offenders);
in
if offenders == [ ] then
  pkgs.runCommand "secrets-no-dead-credentials" { } ''
    echo "no dead credentials re-declared" > $out
  ''
else
  throw ''
    the primary host declares age.secrets that duplicate a credential owned
    elsewhere:

    ${report}

    A second copy cannot stay in sync with a credential that is rewritten on
    refresh. Drop the declaration and read the real location, or -- if the
    ownership genuinely moved here -- remove the entry from
    tests/secrets-no-dead-credentials.nix in the same commit.
  ''
