dcgTarget="@claudeConfig@"
dcgFallbackSource="@fallbackSource@"
dcgFallbackSha="@fallbackSha@"
dcgMarker="@fallbackMarker@"
dcgUserLayer="@userLayer@"
dcgRemedy=@remedy@

if @notDryRun@; then

  # What a PREVIOUS activation seeded, read before anything below
  # rewrites or clears the marker. Empty when there is no marker —
  # i.e. when the target is not the fallback, or never was.
  #
  # `|| dcgSeededSha=""` on every capture: home-manager inlines these
  # entries into one `set -eu` script, so an unguarded failing command
  # substitution here would abort the WHOLE activation — which is the
  # exact collateral damage the two-entry split exists to prevent. A
  # missing or garbled marker must cost the refresh, nothing else.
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

  # ── Arm 1: absent → seed, loudly ────────────────────────────────
  # -e is false for a dangling symlink, so -L is tested separately:
  # a dangling link must NOT be seeded through (install would follow
  # it and write wherever it points). It falls to arm 2 instead.
  if [ ! -e "$dcgTarget" ] && [ ! -L "$dcgTarget" ]; then
    @coreutils@/bin/mkdir -p "$(@coreutils@/bin/dirname "$dcgTarget")"
    # Same-directory temp + rename, exactly as the marker write below.
    # `install` straight onto the live path is a WINDOW: dcg reads this
    # file on every bare-`dcg` hook invocation, i.e. once per Bash tool
    # call, and a read landing mid-write sees partial TOML. dcg treats a
    # parse error as "no user layer" and fail-opens SILENTLY on the
    # override rules — the same shape as the outage this module exists
    # to end, just narrowed to the width of one write. rename(2) is
    # atomic within a filesystem, so a concurrent reader sees either the
    # whole old file or the whole new one and never a torn one.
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

  # ── Arm 1b: still the fallback we seeded, but a DIFFERENT one ───
  #
  # The seed arm above only fires on an absent target, so without this
  # branch a host already running the seeded fallback never picks up an
  # edit to home/dcg-fallback.toml — and, worse, goes QUIET about it:
  # the `cmp` below would run against the new store path, fail, and
  # take the "operator's own file is in force" branch, deleting the
  # marker and stopping the notification while the bytes on disk stayed
  # the OLD fallback. See "WHY A SEEDED TARGET IS REFRESHED" above.
  #
  # The equality with $dcgSeededSha is the whole licence to write: the
  # target still hashes to exactly what a previous activation put
  # there, so there is nothing of the operator's to lose. Anything else
  # — their real list, or this seed with one line added — is theirs and
  # falls through untouched.
  elif [ -n "$dcgTargetSha" ] \
    && [ -n "$dcgSeededSha" ] \
    && [ "$dcgTargetSha" = "$dcgSeededSha" ] \
    && [ "$dcgTargetSha" != "$dcgFallbackSha" ]; then
    # Atomic for the same reason as the seed arm above.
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

  # ── The marker, and the desktop notification ────────────────────
  #
  # Keyed on the CURRENT state, not on whether this run did the
  # seeding: a host that was seeded three rebuilds ago is just as
  # degraded as one seeded a second ago, and the operator who has not
  # fixed it yet is exactly the one who needs telling again.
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

    # Best-effort, and deliberately so: activation must not fail
    # because nobody is logged in. `|| true` covers a missing daemon,
    # the socket test covers a pre-login activation where there is no
    # bus at all, and `timeout` covers the remaining case — a bus that
    # accepts the call and never answers. A notification channel that
    # can wedge a rebuild is worse than no notification channel.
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
