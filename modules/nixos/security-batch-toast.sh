[ -e @recordOf@ ] || exit 0
@libnotify@/bin/notify-send -u critical "security-batch @name@ FAILED" \
  "$(@jq@/bin/jq -r .summary @recordOf@ | @coreutils@/bin/head -c 300)" \
  || echo "notify-send failed; @recordOf@ still reaches Claude"
