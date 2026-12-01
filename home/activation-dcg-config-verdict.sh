dcgTarget="@claudeConfig@"

if @notDryRun@; then
  # Ask dcg itself whether the user layer actually loaded.
  #
  # dcg's own loader is the oracle. Re-implementing a TOML parse or a
  # readlink check here would be a second implementation to drift;
  # `dcg config --format json` reports per-layer status straight out
  # of the code path the hook uses (loaded / missing / invalid /
  # rejected), with the parse error in `.detail`.
  #
  # cd / because dcg auto-discovers a project .dcg.toml from the cwd
  # and would report a layer that has nothing to do with this check.
  # env -u because DCG_CONFIG / DCG_FORMAT in the activation
  # environment would silently redirect what gets validated.
  dcgUser=$(
    cd / \
      && @coreutils@/bin/env -u DCG_CONFIG -u DCG_FORMAT \
           XDG_CONFIG_HOME="$HOME/.config" \
           @dcg@/bin/dcg config --format json 2>/dev/null \
      | @jq@/bin/jq -c '.config_sources[] | select(.level == "user")'
  ) || dcgUser=""

  dcgStatus=$(@coreutils@/bin/printf '%s' "$dcgUser" \
    | @jq@/bin/jq -r '.status // "unreadable"' 2>/dev/null) || dcgStatus=""
  dcgDetail=$(@coreutils@/bin/printf '%s' "$dcgUser" \
    | @jq@/bin/jq -r '.detail // "(dcg reported no detail)"' 2>/dev/null) \
    || dcgDetail="(dcg reported no detail)"

  if [ "$dcgStatus" != "loaded" ]; then
    @coreutils@/bin/printf '%s\n' \
      "" \
      "################################################################" \
      "#  dcg: USER CONFIG LAYER IS NOT LOADED - activation refused" \
      "#" \
      "#  ~/.config/dcg/config.toml -> $dcgTarget" \
      "#  dcg reports status: ${dcgStatus:-<no answer from dcg config>}" \
      "#  detail: $dcgDetail" \
      "#" \
      "#  In this state dcg still runs, still exits 0, and drops your" \
      "#  ENTIRE override list. curl -X DELETE would be PERMITTED with" \
      "#  no output on stdout or stderr, while rm -rf / would still be" \
      "#  denied by a built-in pack - so the guard would look alive." \
      "#" \
      "#  Every other activation step has already run; this generation" \
      "#  is simply refusing to report success. Nothing else was" \
      "#  skipped on account of dcg." \
      "#" \
      "#  Activation is failing on purpose rather than repairing the" \
      "#  file, because the file is yours and repairing it would" \
      "#  destroy what you were editing." \
      "#" \
      "#  Fix the TOML (the parse error above names the line), then" \
      "#  rerun. Verify with: dcg config" \
      "################################################################" \
      "" \
      >&2
    exit 1
  fi
fi
