#!/usr/bin/env bash
# Shared by so-import.sh, so-close-stale.sh and so-provision.sh. Source it,
# do not run it.
#
# so_login sets SO_JWT. Two accounts:
#   - On the SecObserve host (nuc): SecObserve's local superuser `importer`
#     (its ADMIN_USER, services/secobserve) with ADMIN_PASSWORD from
#     SecObserve's own .env. `admin` is the owner's Authelia login and
#     refuses passwords.
#   - Elsewhere: SO_USER (import-<host>) with the password in
#     SO_PASSWORD_FILE, a Maintainer of its own product group only
#     (so-importers.sh creates it on nuc).
# SecObserve rate-limits logins (HTTP 429 after a handful within a minute),
# so with SO_JWT_FILE the first login of a run stores the JWT there (0600)
# and later calls reuse it. Neither password nor JWT goes on a command line.
#
# Env: SO_URL (required), SO_ENV_FILE (default /opt/secobserve/.env),
#      SO_USER + SO_PASSWORD_FILE (instead of SO_ENV_FILE), SO_JWT_FILE

: "${SO_URL:?SO_URL is required}"
SO_ENV_FILE="${SO_ENV_FILE:-/opt/secobserve/.env}"

so_login() {
  [ -z "${SO_JWT:-}" ] || return 0
  if [ -n "${SO_JWT_FILE:-}" ] && [ -s "$SO_JWT_FILE" ]; then
    SO_JWT=$(cat "$SO_JWT_FILE")
    return 0
  fi
  local password user
  if [ -n "${SO_PASSWORD_FILE:-}" ]; then
    user="${SO_USER:?SO_USER is required with SO_PASSWORD_FILE}"
    password=$(cat "$SO_PASSWORD_FILE" 2>/dev/null) || {
      echo "secobserve: cannot read $SO_PASSWORD_FILE" >&2
      return 1
    }
  else
    user=importer
    if [ ! -r "$SO_ENV_FILE" ]; then
      echo "secobserve: cannot read $SO_ENV_FILE" >&2
      return 1
    fi
    password=$(grep -m1 '^ADMIN_PASSWORD=' "$SO_ENV_FILE" | cut -d= -f2-)
  fi
  if [ -z "$password" ]; then
    echo "secobserve: no password for $user" >&2
    return 1
  fi
  # --retry also covers 429 (curl treats it as transient).
  SO_JWT=$(jq -n --arg u "$user" --arg p "$password" '{username: $u, password: $p}' \
    | curl -sS --fail-with-body --max-time 30 --retry 3 --retry-delay 30 \
        -X POST "$SO_URL/api/authentication/authenticate/" \
        -H 'Content-Type: application/json' --data @- \
    | jq -er .jwt) || { echo "secobserve: login as $user failed" >&2; return 1; }
  if [ -n "${SO_JWT_FILE:-}" ]; then
    (umask 077 && printf '%s' "$SO_JWT" > "$SO_JWT_FILE")
  fi
}

so_auth() { printf 'Authorization: JWT %s\n' "$SO_JWT"; }

# so_api METHOD PATH [JSON body on stdin for POST/PATCH]
so_api() {
  local method="$1" path="$2"
  case "$method" in
    POST|PATCH)
      curl -sS --fail-with-body --max-time 60 -X "$method" "$SO_URL$path" \
        -H @<(so_auth) -H 'Content-Type: application/json' --data @- ;;
    *)
      curl -sS --fail-with-body --max-time 60 -X "$method" "$SO_URL$path" -H @<(so_auth) ;;
  esac
}

# so_find ENDPOINT NAME: the object (JSON) with exactly this name, or nothing.
# The API's name filter is a substring match.
so_find() {
  curl -sS --fail-with-body --max-time 60 -G "$SO_URL/api/$1/" -H @<(so_auth) \
      --data-urlencode "name=$2" --data-urlencode page_size=100 \
    | jq -c --arg n "$2" '[.results[] | select(.name == $n)][0] // empty'
}

# so_ensure_group NAME: prints the product group's id, creating it if needed.
so_ensure_group() {
  local id
  id=$(so_find product_groups "$1" | jq -r '.id // empty') || return 1
  if [ -z "$id" ]; then
    id=$(jq -n --arg n "$1" '{name: $n, description: "Created by vuln_scan, described by so-provision."}' \
      | so_api POST /api/product_groups/ | jq -er .id) || return 1
    echo "secobserve: created product group $1" >&2
  fi
  printf '%s\n' "$id"
}

# so_ensure_product NAME [GROUP]: prints the product's id, creating it (in
# GROUP) if needed. so-provision fills in the metadata later.
so_ensure_product() {
  local id group_id=""
  id=$(so_find products "$1" | jq -r '.id // empty') || return 1
  if [ -z "$id" ]; then
    if [ -n "${2:-}" ]; then
      group_id=$(so_ensure_group "$2") || return 1
    fi
    id=$(jq -n --arg n "$1" --arg g "$group_id" \
        '{name: $n, description: "Created by vuln_scan, described by so-provision."}
         + (if $g == "" then {} else {product_group: ($g | tonumber)} end)' \
      | so_api POST /api/products/ | jq -er .id) || return 1
    echo "secobserve: created product $1${2:+ in $2}" >&2
  fi
  printf '%s\n' "$id"
}
