#!/usr/bin/env bash
# Uploads one report into SecObserve (services/secobserve, on trial as a
# DefectDojo replacement). The scan scripts call it after their DefectDojo
# import when SO_URL is set; a failure here must never fail the DefectDojo
# path, so callers only log it.
#
# SecObserve keys an import by product, upload file name and origin (here the
# Docker image): observations from an earlier upload with the same key that
# are missing from the new file get resolved. So --upload-name must stay the
# same for the same target from night to night, and differ between targets
# (one name for two images would resolve each other's observations).
#
# The product is created on first use (SecObserve's upload refuses unknown
# products). Authentication: the SecObserve admin with the password from
# SecObserve's own .env, which only exists on the SecObserve host (nuc). The
# JWT is fetched per invocation and never put on a command line.
#
# Usage: so-import.sh --file report.json --product nuc --upload-name trivy-x.cdx.json
#          [--docker-image <image:tag>]
# Env:   SO_URL       backend base URL (http://127.0.0.1:8103 on nuc)
#        SO_ENV_FILE  default /opt/secobserve/.env
set -euo pipefail

: "${SO_URL:?SO_URL is required}"
SO_ENV_FILE="${SO_ENV_FILE:-/opt/secobserve/.env}"

file="" product="" upload_name="" docker_image=""
while [ $# -gt 0 ]; do
  case "$1" in
    --file) file="$2"; shift 2 ;;
    --product) product="$2"; shift 2 ;;
    --upload-name) upload_name="$2"; shift 2 ;;
    --docker-image) docker_image="$2"; shift 2 ;;
    *) echo "so-import: unknown argument: $1" >&2; exit 2 ;;
  esac
done
for var in file product upload_name; do
  if [ -z "${!var}" ]; then
    echo "so-import: --${var//_/-} is required" >&2
    exit 2
  fi
done
if [ ! -e "$file" ]; then
  echo "so-import: report file missing: $file" >&2
  exit 2
fi
if [ ! -r "$SO_ENV_FILE" ]; then
  echo "so-import: cannot read $SO_ENV_FILE" >&2
  exit 1
fi

password=$(grep -m1 '^ADMIN_PASSWORD=' "$SO_ENV_FILE" | cut -d= -f2-)
if [ -z "$password" ]; then
  echo "so-import: no ADMIN_PASSWORD in $SO_ENV_FILE" >&2
  exit 1
fi
jwt=$(jq -n --arg p "$password" '{username: "admin", password: $p}' \
  | curl -sS --fail-with-body --max-time 30 -X POST "$SO_URL/api/authentication/authenticate/" \
      -H 'Content-Type: application/json' --data @- \
  | jq -er .jwt) || { echo "so-import: login failed" >&2; exit 1; }
auth() { printf 'Authorization: JWT %s\n' "$jwt"; }

# The name filter is a substring match: pick the exact name.
product_id=$(curl -sS --fail-with-body --max-time 30 -G "$SO_URL/api/products/" \
    -H @<(auth) --data-urlencode "name=$product" --data-urlencode page_size=100 \
  | jq -r --arg n "$product" '[.results[] | select(.name == $n)][0].id // empty')
if [ -z "$product_id" ]; then
  jq -n --arg n "$product" '{name: $n, description: "Created by so-import.sh (vuln_scan)."}' \
    | curl -sS --fail-with-body --max-time 30 -X POST "$SO_URL/api/products/" \
        -H @<(auth) -H 'Content-Type: application/json' --data @- >/dev/null \
    || { echo "so-import: creating product $product failed" >&2; exit 1; }
  echo "so-import: created product $product"
fi

args=(--form-string "product_name=$product" -F "file=@$file;filename=$upload_name")
if [ -n "$docker_image" ]; then
  args+=(--form-string "docker_image_name_tag=$docker_image")
fi
response=$(curl -sS --fail-with-body --max-time 600 -X POST \
  "$SO_URL/api/import/file_upload_observations_by_name/" -H @<(auth) "${args[@]}") || {
  echo "so-import: upload of $upload_name into $product failed: $response" >&2
  exit 1
}
echo "$response" | jq -r --arg u "$upload_name" \
  '"secobserve: \($u): \(.observations_new) new, \(.observations_updated) updated, \(.observations_resolved) resolved"' 2>/dev/null \
  || echo "secobserve: imported $upload_name"
