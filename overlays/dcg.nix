# dcg, Destructive Command Guard
# (https://github.com/Dicklesworthstone/destructive_command_guard): a PreToolUse
# guard that reads a Claude Code hook payload on stdin and, for a destructive
# command, prints a banner and `hookSpecificOutput.permissionDecision = "deny"`
# JSON.
#
# The decision is the stdout JSON, not the exit code: bare `dcg`, the form
# ~/.claude/settings.json registers, exits 0 on deny and allow alike. Do not
# switch the hook to `dcg hook` for its exit 1: it speaks batch JSONL, so Claude
# Code would never see a permissionDecision.
#
# Packaged and pinned to a release commit: its behaviour is a security boundary,
# and its consumers fail open when it is missing. Bump `rev` and `version`
# together; postPatch and installCheckPhase check that they agree.
#
# postPatch drops upstream's nightly-only `-Z threads` rustflags and
# rust-toolchain.toml. aws-lc-sys builds C via cmake, so dontUseCmakeConfigure
# keeps cmake's hook off the configure phase. Upstream's tests need an
# installed `dcg`, so installCheckPhase asserts the hook protocol instead.
final: prev:
let
  version = "0.12.5";
  # Commit that refs/tags/v0.12.5 peels to.
  rev = "d921fe84f7bbf56438e7b930047ab41e0dcb292d";

  # A store file, not a heredoc in the phase: Nix `''` re-indents the body and
  # the terminator would stop terminating. The reason string feeds both the
  # fixture and the assertion, so they cannot drift.
  dcgFixtureReason = "installCheck fixture rule, not a built-in pack";
  dcgFixtureConfig = prev.writeText "dcg-installcheck-config.toml" ''
    [general]
    verbose = false

    # Pinned off, and the phase below asserts the pin holds.
    #
    # `general.self_heal_hook` defaults to TRUE upstream, and true means a
    # denying bare-`dcg` invocation rewrites $HOME/.claude/settings.json
    # (cli.rs:13262 — the path is hardcoded off $HOME). The probe below is
    # exactly such an invocation, so a fixture that omitted this key ran it
    # with self-heal ARMED and was harmless only because the sandbox HOME
    # happened to contain no settings.json — an assumption about $TMPDIR
    # that nothing asserted, and that a later `mkdir`/`cp` in this phase
    # could quietly falsify.
    #
    # A build-time probe that can write to a path named after a real
    # Claude Code permission surface is the wrong shape whatever the
    # sandbox makes of it, so the phase now plants a settings.json and
    # asserts it comes back byte-identical. Drop this line and that
    # assertion fails.
    self_heal_hook = false

    [overrides]
    allow = []
    block = [
        { pattern = "curl.*-X\\s+(DELETE|PUT|PATCH)", reason = "${dcgFixtureReason}" },
    ]
  '';

  # Stand-in settings.json for the self-heal assertion. It must exist: with no
  # file, a denying run creates nothing, so the assertion would pass with or
  # without the pin. dcg is registered indirectly (a "Bash" matcher pointing at
  # another program), so the entry ensure_hook_registered() looks for is absent,
  # which arms the repair branch.
  dcgFixtureSettings = prev.writeText "dcg-installcheck-settings.json" ''
    {
      "hooks": {
        "PreToolUse": [
          {
            "matcher": "Bash",
            "hooks": [
              {
                "type": "command",
                "command": "/nonexistent/.claude/hooks/bash-guard.py"
              }
            ]
          }
        ]
      }
    }
  '';
in
{
  dcg = prev.rustPlatform.buildRustPackage {
    pname = "dcg";
    inherit version;

    src = prev.fetchFromGitHub {
      owner = "Dicklesworthstone";
      repo = "destructive_command_guard";
      inherit rev;
      hash = "sha256-cBi1b4/OEzkaiPC40y3rr1nM++eLUOHyYCy/hpt3gGg=";
    };

    cargoHash = "sha256-0mde/kHnw/owTyp5KSq+ybf3o0o253rW6jhtj0hWFes=";

    postPatch = ''
      rm -f .cargo/config.toml rust-toolchain.toml

      # `version` vs `rev` drift guard. `[package]` is the first table in
      # upstream's Cargo.toml, so the first column-0 `version = ` line is
      # the crate version. Fails the build before a single crate compiles.
      srcVersion=$(sed -n 's/^version = "\(.*\)"$/\1/p' Cargo.toml | head -n 1)
      if [ "$srcVersion" != "${version}" ]; then
        echo "dcg: overlay version/rev disagree." >&2
        echo "  overlays/dcg.nix version = ${version}" >&2
        echo "  overlays/dcg.nix rev     = ${rev}" >&2
        echo "  Cargo.toml at that rev   = $srcVersion" >&2
        echo "Bump BOTH, or the closure ships $srcVersion labelled ${version}." >&2
        exit 1
      fi
    '';

    nativeBuildInputs = with prev; [ cmake pkg-config ];
    dontUseCmakeConfigure = true;

    doCheck = false;

    # The behaviour this host depends on, against the binary about to be
    # installed: a destructive HTTP verb gets a stdout `deny` and a benign
    # command no decision, under a config written here, and the probe leaves the
    # visible settings.json untouched.
    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck

      # The BUILT binary agrees with the label. postPatch already tied
      # `version` to the source; this ties it to the artifact, so the two
      # together mean `pkgs.dcg.version` cannot be a claim about a binary
      # that was never produced. The machine-readable string is on stdout;
      # the decorated banner goes to stderr, hence the redirect.
      binVersion=$($out/bin/dcg --version 2>/dev/null | head -n 1 | tr -d '[:space:]')
      if [ "$binVersion" != "${version}" ]; then
        echo "dcg installCheck: --version printed '$binVersion', pinned version is '${version}'" >&2
        exit 1
      fi

      export HOME="$TMPDIR/dcg-installcheck"
      mkdir -p "$HOME/.config/dcg"
      cp ${dcgFixtureConfig} "$HOME/.config/dcg/config.toml"

      # Planted so the self-heal assertion after the probe is about a file
      # dcg could actually have rewritten. 0644 rather than a bare `cp`
      # from the store, which would land read-only and make the assertion
      # pass on a permission error instead of on the pin.
      install -D -m 0644 ${dcgFixtureSettings} "$HOME/.claude/settings.json"
      settings_before=$(sha256sum "$HOME/.claude/settings.json" | cut -d' ' -f1)

      deny_out=$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"curl -X DELETE https://example.com/x"}}' \
        | $out/bin/dcg || true)
      case "$deny_out" in
        *'"permissionDecision"'*'"deny"'*) : ;;
        *)
          echo "dcg installCheck: destructive command was NOT denied" >&2
          echo "$deny_out" >&2
          exit 1
          ;;
      esac

      # A `deny` alone proves too little. dcg ships built-in packs, and a
      # future pack that happens to cover destructive HTTP verbs would
      # satisfy the check above on a build where the fixture config was
      # never opened — which is precisely the "guard looks alive while its
      # config is unread" shape this package exists to detect. So the deny
      # has to be ATTRIBUTED to the fixture, two ways:
      #
      #   - it carries the fixture's own reason string, and
      #   - it carries neither ruleId nor packId. dcg tags a pack match
      #     with those and an `[overrides]` match with neither, so their
      #     absence is the positive marker of a user-config decision.
      #
      # Same pair of assertions the vm-base lane makes against the deployed
      # binary (tests/base.nix, dcg_assert_denied_by_user_config).
      case "$deny_out" in
        *'${dcgFixtureReason}'*) : ;;
        *)
          echo "dcg installCheck: the deny does not carry the fixture's reason" >&2
          echo "  expected to find: ${dcgFixtureReason}" >&2
          echo "$deny_out" >&2
          exit 1
          ;;
      esac
      case "$deny_out" in
        *'"packId"'* | *'"ruleId"'*)
          echo "dcg installCheck: the deny came from a built-in pack, not from" >&2
          echo "  the fixture config - so it proves nothing about the config" >&2
          echo "  path being read at all" >&2
          echo "$deny_out" >&2
          exit 1
          ;;
      esac

      # Answering must not EDIT a Claude Code permission surface. That
      # invocation above is the one that reaches ensure_hook_registered()
      # (main.rs:1534 — bare `dcg` on a payload that denies; the
      # subcommands never get there), so this is the only place in the
      # build where the check is meaningful.
      settings_after=$(sha256sum "$HOME/.claude/settings.json" | cut -d' ' -f1)
      if [ "$settings_after" != "$settings_before" ]; then
        echo "dcg installCheck: the probe REWROTE the planted settings.json." >&2
        echo "  general.self_heal_hook is armed - either the pin is gone from" >&2
        echo "  the fixture config in overlays/dcg.nix, or it no longer" >&2
        echo "  suppresses ensure_hook_registered(). On a real host that runs" >&2
        echo "  once per Bash tool call and inserts dcg ahead of the operator" >&2
        echo "  guard at PreToolUse[0]." >&2
        echo "  sha256 before: $settings_before" >&2
        echo "  sha256 after:  $settings_after" >&2
        cat "$HOME/.claude/settings.json" >&2
        exit 1
      fi

      allow_out=$(printf '%s' '{"tool_name":"Bash","tool_input":{"command":"ls -la"}}' \
        | $out/bin/dcg || true)
      case "$allow_out" in
        *permissionDecision*)
          echo "dcg installCheck: benign command produced a permission decision" >&2
          echo "$allow_out" >&2
          exit 1
          ;;
      esac

      runHook postInstallCheck
    '';

    meta = {
      description = "Blocks destructive shell commands from AI coding agents (PreToolUse hook)";
      homepage = "https://github.com/Dicklesworthstone/destructive_command_guard";
      # Not plain MIT: the rider denies all rights to OpenAI, Anthropic and
      # their affiliates, which no FSF/OSI/DFSG reading counts as free. Marked
      # unfree-but-redistributable; the flake sets allowUnfree.
      license = {
        shortName = "MIT-with-OpenAI-Anthropic-rider";
        fullName = "MIT License (with OpenAI/Anthropic Rider)";
        url = "https://github.com/Dicklesworthstone/destructive_command_guard/blob/${rev}/LICENSE";
        free = false;
        redistributable = true;
      };
      mainProgram = "dcg";
      platforms = prev.lib.platforms.linux;
    };
  };
}
