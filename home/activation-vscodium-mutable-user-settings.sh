@mutableSettingsFn@

# Pre-merge, because afterwards live == declared for every overlapping
# key and the evidence that one was overridden is gone. Never allowed
# to fail the activation: it is a reporting aid, not a gate.
if @notDryRun@; then
  @driftTool@/bin/vscodium-drift-tool record \
    --live @settingsPath@ \
    --declared @declaredSettings@ \
    --state-dir @driftDir@ || true
fi

if vscodeMutableSettings @settingsPath@ @declaredSettings@; then
  @coreutils@/bin/rm -f @mergeFailedMarker@ || true
else
  vscodiumMergeStatus=$?
  if @notDryRun@; then
    @coreutils@/bin/mkdir -p @driftDir@ || true
    @coreutils@/bin/printf \
      '{\n  "failed_at": "%s",\n  "status": %s\n}\n' \
      "$(@coreutils@/bin/date -Iseconds)" \
      "$vscodiumMergeStatus" \
      > @mergeFailedMarker@ || true
  fi
  errorEcho "VSCodium settings merge failed (status $vscodiumMergeStatus); declared settings not applied this activation, live file left as it was. Reported by nixos-drift-analyzer."
  @libnotify@/bin/notify-send --urgency=normal \
    "VSCodium settings not applied" \
    "The declared settings could not be merged; your live file was left alone. Inspect: journalctl --user -u home-manager-@username@.service" \
    || true
fi
