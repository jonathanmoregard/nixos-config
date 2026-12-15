# scraper_ready <max seconds>: the scraper's API answers GET /health on host
# :8123 with status ok. The body is taken whole first, so curl's own exit
# status counts: a transfer that fails after an ok body (exit 28, the
# timeout) is not ready. The scraper's one readiness rule: lib/script.nix
# inlines this file (@scraperReady@) into the drained roll's ready()
# (research-vm-roll.sh) and into its watchdog's probe
# (scraper-healthcheck.sh), so the roll's give-up hands the VM to a watchdog
# that judges it the same way.
scraper_ready() {
  local body
  body=$(curl -fsS -m "$1" http://127.0.0.1:8123/health 2>/dev/null) || return 1
  jq -e '.status == "ok"' <<<"$body" >/dev/null 2>&1
}
