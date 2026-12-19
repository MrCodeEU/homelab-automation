#!/usr/bin/env bash
set -euo pipefail

# compose-deploy.sh does not recreate a container for a bind-mounted file
# change, so a loki.yml edit alone never reaches Loki. Restart it when
# loki.yml differs from the one it was last restarted with (stamp, as in the
# ntfy hook), not on every deploy.
stamp=.loki-config-restarted.sha256
want=$(sha256sum loki/loki.yml | cut -d" " -f1)
if [ "$(cat "$stamp" 2>/dev/null)" != "$want" ]; then
  docker restart loki >/dev/null
  printf "%s\n" "$want" >"$stamp"
  echo "loki: loki.yml changed - restarted"
else
  echo "loki: loki.yml unchanged - not restarted"
fi

GRAFANA_URL="http://127.0.0.1:3000"
GRAFANA_USER="${GRAFANA_ADMIN_USER:-grafana-admin}"

if [ -z "${GRAFANA_ADMIN_PASSWORD:-}" ]; then
  echo "FAILED: GRAFANA_ADMIN_PASSWORD is empty."
  exit 1
fi

for attempt in $(seq 1 30); do
  # No credentials: on the first deploy after the admin move below, the
  # GRAFANA_USER login does not exist yet.
  if curl -fsS "${GRAFANA_URL}/api/health" >/dev/null; then
    break
  fi

  if [ "$attempt" -eq 30 ]; then
    echo "FAILED: Grafana API did not become ready."
    exit 1
  fi

  sleep 2
done

# Until 2026-12 the local admin was "admin", the same login as the Authelia
# admin, so Grafana's OAuth sync could not create a user for it. That user
# (id 1) holds the OAuth link now and stays the Authelia admin's user. The
# local break-glass admin is a separate user (GRAFANA_USER), created here
# from the old login. The old login's password is replaced with a random one
# as the last step, so a failed run is retried on the next deploy, and
# afterwards only the Authelia login reaches that user.
LEGACY_USER="admin"
legacy() { curl -fsS -u "${LEGACY_USER}:${GRAFANA_ADMIN_PASSWORD}" "$@"; }
if [ "$GRAFANA_USER" != "$LEGACY_USER" ] && legacy "${GRAFANA_URL}/api/user" >/dev/null 2>&1; then
  legacy_id="$(legacy "${GRAFANA_URL}/api/user" | jq -r .id)"
  new_id="$(legacy "${GRAFANA_URL}/api/users/lookup?loginOrEmail=${GRAFANA_USER}" 2>/dev/null | jq -r .id || true)"
  if [ -z "$new_id" ]; then
    new_id="$(jq -nc --arg l "$GRAFANA_USER" --arg p "$GRAFANA_ADMIN_PASSWORD" \
      '{name: "Grafana local admin", login: $l, email: ($l + "@localhost"), password: $p}' |
      legacy -H "Content-Type: application/json" -X POST -d @- "${GRAFANA_URL}/api/admin/users" | jq -r .id)"
  fi
  legacy -H "Content-Type: application/json" -X PUT -d '{"isGrafanaAdmin":true}' \
    "${GRAFANA_URL}/api/admin/users/${new_id}/permissions" >/dev/null
  legacy -H "Content-Type: application/json" -X PATCH -d '{"role":"Admin"}' \
    "${GRAFANA_URL}/api/org/users/${new_id}" >/dev/null
  # Proves the new login works before the old one is locked.
  curl -fsS -u "${GRAFANA_USER}:${GRAFANA_ADMIN_PASSWORD}" "${GRAFANA_URL}/api/user" >/dev/null
  # Not the HTTP API: it refuses a password change for a user with an OAuth
  # link (PUT /api/admin/users/1/password returned 403 on 2026-12-18). The
  # CLI writes the database directly.
  head -c 33 /dev/urandom | base64 |
    docker exec -i grafana grafana cli --homepath /usr/share/grafana \
      admin reset-admin-password --user-id "$legacy_id" --password-from-stdin >/dev/null
  echo "grafana: local admin moved to ${GRAFANA_USER}; ${LEGACY_USER} is now Authelia-only"
fi

delete_datasource() {
  local name="$1"
  local encoded_name
  encoded_name="$(printf '%s' "$name" | sed 's/ /%20/g')"

  curl -fsS -u "${GRAFANA_USER}:${GRAFANA_ADMIN_PASSWORD}" \
    -X DELETE "${GRAFANA_URL}/api/datasources/name/${encoded_name}" >/dev/null 2>&1 || true
}

create_datasource() {
  local payload="$1"

  curl -fsS -u "${GRAFANA_USER}:${GRAFANA_ADMIN_PASSWORD}" \
    -H "Content-Type: application/json" \
    -X POST \
    -d "${payload}" \
    "${GRAFANA_URL}/api/datasources" >/dev/null
}

delete_datasource "Prometheus"
delete_datasource "Loki"

# KEEP IN SYNC with provisioning/datasources/datasources.yml — this hook
# re-creates the datasources via API on every deploy and therefore wins
# over file provisioning. VictoriaMetrics replaced Prometheus (PromQL-
# compatible); name/uid stay "prometheus" so dashboards are untouched.
create_datasource '{
  "name": "Prometheus",
  "uid": "prometheus",
  "type": "prometheus",
  "access": "proxy",
  "url": "http://victoriametrics:8428",
  "isDefault": true
}'

create_datasource '{
  "name": "Loki",
  "uid": "loki",
  "type": "loki",
  "access": "proxy",
  "url": "http://loki:3100"
}'

echo "SUCCESS: Grafana datasources converged to stable UIDs."

# Alert rules, contact points and the notification policy are file-provisioned
# (provisioning/alerting/), but Grafana reads them only at startup. Reload so a
# changed file applies without a container restart.
curl -fsS -u "${GRAFANA_USER}:${GRAFANA_ADMIN_PASSWORD}" \
  -X POST "${GRAFANA_URL}/api/admin/provisioning/alerting/reload" >/dev/null
echo "SUCCESS: Grafana alerting provisioning reloaded."

# The deploy copies files but never deletes (roles::services::service,
# recurse => remote without purge), so the dashboards moved into folders on
# 2026-12-19 would stay behind at the top level as duplicate uids. Remove
# exactly those copies.
for f in homelab-overview homelab-healthreport homelab-storage homelab-speedtest \
  homelab-ziti-mesh homelab-security homelab-crowdsec homelab-dmarc \
  homelab-web-traffic homelab-homeassistant; do
  if [ -f "dashboards/${f}.json" ]; then
    rm -f "dashboards/${f}.json"
    echo "grafana: removed old top-level dashboards/${f}.json"
  fi
done

# Dashboard providers (provisioning/dashboards/) are also read only at
# startup; the JSON files themselves are rescanned every 30 s. Reload so a
# provider change (2026-12-19: one folder per subdirectory) applies now.
curl -fsS -u "${GRAFANA_USER}:${GRAFANA_ADMIN_PASSWORD}" \
  -X POST "${GRAFANA_URL}/api/admin/provisioning/dashboards/reload" >/dev/null
echo "SUCCESS: Grafana dashboard provisioning reloaded."

# Retired folders: "Homelab" held every dashboard before the subfolders,
# "Zero trust" held only the Ziti alert rules (now in Infrastructure, moved
# by the alerting reload above). Remove such a folder once it holds neither
# a dashboard nor an alert rule, so nothing made in the UI is lost.
gapi() { curl -fsS -u "${GRAFANA_USER}:${GRAFANA_ADMIN_PASSWORD}" "$@"; }
for title in "Homelab" "Zero trust"; do
  uid="$(gapi "${GRAFANA_URL}/api/folders" | jq -r --arg t "$title" '.[] | select(.title == $t) | .uid' | head -n 1)"
  [ -n "$uid" ] || continue
  dashboards="$(gapi "${GRAFANA_URL}/api/search?folderUIDs=${uid}" | jq 'length')"
  rules="$(gapi "${GRAFANA_URL}/api/v1/provisioning/alert-rules" | jq --arg u "$uid" '[.[] | select(.folderUID == $u)] | length')"
  if [ "$dashboards" = "0" ] && [ "$rules" = "0" ]; then
    gapi -X DELETE "${GRAFANA_URL}/api/folders/${uid}" >/dev/null
    echo "SUCCESS: removed the empty retired folder \"${title}\"."
  else
    echo "NOTE: retired folder \"${title}\" still holds ${dashboards} dashboard(s), ${rules} alert rule(s) - kept."
  fi
done
