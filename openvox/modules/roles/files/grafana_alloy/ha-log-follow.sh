#!/usr/bin/env bash
# Streams the Home Assistant core log into /var/log/homeassistant/core.log,
# which Alloy tails (job "homeassistant"). HAOS runs no Alloy of its own and
# /api/error_log is gone (404 on 2026.12); the Supervisor log stream,
# proxied by HA at /api/hassio/core/logs/follow, works with the long-lived
# token the metrics scrape already uses.
#
# "Range: entries=:-1:" starts the stream at the newest entry, so a
# reconnect does not replay the backlog. sed strips the ANSI colour codes.
# The token comes from a 0600 header file (-H @file), never from argv.
set -uo pipefail
: "${HA_URL:?HA_URL is required}"
header_file="${HA_AUTH_HEADER_FILE:-/etc/ha-log-follow/auth-header}"
out="${HA_LOG_FILE:-/var/log/homeassistant/core.log}"

while true; do
  curl -sfN -H "@${header_file}" -H "Accept: text/plain" -H "Range: entries=:-1:" \
    "${HA_URL}/api/hassio/core/logs/follow" |
    sed -u -E 's/\x1b\[[0-9;]*m//g' >>"$out"
  # Stream ended (HA restart, network). Retry without hammering HA, whose
  # ip_ban counts failed requests.
  sleep 30
done
