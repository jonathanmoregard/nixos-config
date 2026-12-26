dcgTarget="@claudeConfig@"
dcgFallbackSource="@fallbackSource@"
dcgFallbackSha="@fallbackSha@"
dcgMarker="@fallbackMarker@"
dcgUserLayer="@userLayer@"
dcgRemedy=@remedy@

if @notDryRun@; then

  # What a PREVIOUS activation seeded, read before anything below
  # rewrites or clears the marker; empty without one. Every capture has its
  # `|| ...=""`: home-manager inlines activation entries into one `set -eu`
  # script, so a failing substitution would abort the whole activation.
  dcgSeededSha=""
  if [ -f "$dcgMarker" ]; then
    dcgSeededSha=$(@jq@/bin/jq -r '.fallback_sha256 // empty' \
      "$dcgMarker" 2>/dev/null) || dcgSeededSha=""
  fi

  # The target's content, by the same measure. Empty for an absent
  # target, a dangling link, or one that cannot be read.
  dcgTargetSha=""
  if [ -f "$dcgTarget" ]; then
    dcgTargetSha=$(@coreutils@/bin/sha256sum "$dcgTarget" 2>/dev/null \
      | @coreutils@/bin/cut -d' ' -f1) || dcgTargetSha=""
  fi

  # Arm 1: absent, so seed. -L is tested too: -e is false for a dangling
  # symlink, and install would write through it.
  if [ ! -e "$dcgTarget" ] && [ ! -L "$dcgTarget" ]; then
    @coreutils@/bin/mkdir -p "$(@coreutils@/bin/dirname "$dcgTarget")"
    # Temp + rename: dcg reads this file on every Bash tool call, and a torn
    # read of partial TOML makes it fail open silently on the override rules.
    @coreutils@/bin/install -m 0644 "$dcgFallbackSource" "$dcgTarget.tmp"
    @coreutils@/bin/mv -f "$dcgTarget.tmp" "$dcgTarget"
    @coreutils@/bin/printf '%s\n' \
      "" \
      "################################################################" \
      "#  dcg: SEEDED BOOTSTRAP FALLBACK CONFIG" \
      "#" \
      "#  $dcgTarget did not exist. home-manager just created it from" \
      "#  nixos-config home/dcg-fallback.toml." \
      "#" \
      "#  Your real dcg pattern list is NOT loaded. The fallback covers" \
      "#  destructive HTTP verbs only; everything else in your list" \
      "#  (adb, and whatever else you have added) is NOT in effect." \
      "#" \
      "#  Left alone, the link would have dangled and dcg would have" \
      "#  dropped the whole user layer silently, permitting" \
      "#  curl -X DELETE with exit 0 and no output at all." \
      "#" \
      "#  Fix: $dcgRemedy." \
      "################################################################" \
      "" \
      >&2

  # Arm 1b: the target still hashes to what an earlier activation seeded, but
  # the fallback has changed: refresh it, or the cmp below would take the old
  # seed for the operator's file and drop the marker. Other content is left
  # alone.
  elif [ -n "$dcgTargetSha" ] \
    && [ -n "$dcgSeededSha" ] \
    && [ "$dcgTargetSha" = "$dcgSeededSha" ] \
    && [ "$dcgTargetSha" != "$dcgFallbackSha" ]; then
    # Temp + rename, as in arm 1.
    @coreutils@/bin/install -m 0644 "$dcgFallbackSource" "$dcgTarget.tmp"
    @coreutils@/bin/mv -f "$dcgTarget.tmp" "$dcgTarget"
    @coreutils@/bin/printf '%s\n' \
      "" \
      "################################################################" \
      "#  dcg: REFRESHED BOOTSTRAP FALLBACK CONFIG" \
      "#" \
      "#  $dcgTarget was still byte-for-byte the fallback an earlier" \
      "#  activation seeded, and nixos-config home/dcg-fallback.toml has" \
      "#  changed since. It has been updated to the current one." \
      "#" \
      "#  Nothing of yours was touched: the refresh only ever replaces" \
      "#  content this module wrote itself." \
      "#" \
      "#  Your real dcg pattern list is STILL NOT loaded. The fallback" \
      "#  covers destructive HTTP verbs only." \
      "#" \
      "#  Fix: $dcgRemedy." \
      "################################################################" \
      "" \
      >&2
  fi

  # Marker and notification follow the current state, not whether this run
  # seeded: a host seeded several rebuilds ago is just as degraded.
  @coreutils@/bin/mkdir -p "$(@coreutils@/bin/dirname "$dcgMarker")"
  if @diffutils@/bin/cmp -s "$dcgTarget" "$dcgFallbackSource"; then
    # Temp + rename, so a reader never sees a half-written object.
    @jq@/bin/jq -n \
      --arg target "$dcgUserLayer" \
      --arg fallback "$dcgFallbackSource" \
      --arg fallbackSha "$dcgFallbackSha" \
      --arg observed "$(@coreutils@/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --arg remedy "$dcgRemedy" \
      '{ schema: 1,
         component: "dcg",
         state: "fallback-active",
         target: $target,
         fallback_source: $fallback,
         fallback_sha256: $fallbackSha,
         observed_at: $observed,
         remedy: $remedy }' \
      > "$dcgMarker.tmp"
    @coreutils@/bin/mv -f "$dcgMarker.tmp" "$dcgMarker"

    # Best effort: activation must not fail because nobody is logged in. The
    # socket test covers a missing bus, `timeout` a bus that never answers.
    dcgBus="/run/user/$(@coreutils@/bin/id -u)/bus"
    if [ -S "$dcgBus" ]; then
      DBUS_SESSION_BUS_ADDRESS="unix:path=$dcgBus" \
        @coreutils@/bin/timeout 5 \
        @libnotify@/bin/notify-send \
          --urgency=critical --app-name=dcg \
          "dcg is running the BOOTSTRAP FALLBACK" \
          "$dcgTarget is nixos-config's fallback, not your pattern list. Destructive HTTP verbs are blocked; nothing else you added is. Fix: $dcgRemedy." \
        || true
    fi
  else
    # Not the fallback → the operator's own file is in force. Clear
    # the marker so its presence keeps meaning something.
    @coreutils@/bin/rm -f "$dcgMarker" "$dcgMarker.tmp"
  fi
fi
