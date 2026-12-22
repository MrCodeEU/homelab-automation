#!/usr/bin/env bash
# Uploads one report into SecObserve (services/secobserve). The scan scripts
# call it after their DefectDojo import when SO_URL is set; a failure here
# must never fail the DefectDojo path, so callers only log it.
#
# SecObserve keys an import by product, branch, service and upload file name
# (not by the Docker image): observations from an earlier upload with the
# same key that are missing from the new file get resolved. So --upload-name
# must stay the same for the same image from night to night, and differ
# between images in one product (one name for two images would resolve each
# other's observations). An empty report under an old name resolves that
# name's observations (so-close-stale.sh).
#
# The product (and its group) is created on first use, SecObserve's upload
# refuses unknown products; so-provision-apply.sh describes it. Login: see
# so-lib.sh.
#
# Usage: so-import.sh --file report.json --product immich --upload-name trivy-x.cdx.json
#          [--product-group "nas host"] [--docker-image <image:tag>]
# Env:   SO_URL, SO_ENV_FILE, SO_JWT_FILE (see so-lib.sh)
set -euo pipefail

# shellcheck source-path=SCRIPTDIR source=so-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/so-lib.sh"

file="" product="" upload_name="" docker_image="" group=""
while [ $# -gt 0 ]; do
  case "$1" in
    --file) file="$2"; shift 2 ;;
    --product) product="$2"; shift 2 ;;
    --product-group) group="$2"; shift 2 ;;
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

so_login
# Compose project names repeat across hosts (iperf3 runs on three), product
# names are unique. When the name belongs to another host's group - or is
# taken where this account cannot see it, so creating it fails - use
# <project>-<host> (so-close-stale.sh knows the suffix).
if [ -n "$group" ]; then
  have=$(so_find products "$product") || have=""
  if { [ -n "$have" ] && [ "$(jq -r '.product_group_name // ""' <<< "$have")" != "$group" ]; } \
      || { [ -z "$have" ] && ! so_ensure_product "$product" "$group" >/dev/null 2>&1; }; then
    product="$product-${group% host}"
  fi
fi
so_ensure_product "$product" "$group" >/dev/null \
  || { echo "so-import: product $product not available" >&2; exit 1; }

args=(--form-string "product_name=$product" -F "file=@$file;filename=$upload_name")
if [ -n "$docker_image" ]; then
  args+=(--form-string "docker_image_name_tag=$docker_image")
fi
response=$(curl -sS --fail-with-body --max-time 600 -X POST \
  "$SO_URL/api/import/file_upload_observations_by_name/" -H @<(so_auth) "${args[@]}") || {
  echo "so-import: upload of $upload_name into $product failed: $response" >&2
  exit 1
}
echo "$response" | jq -r --arg u "$upload_name" --arg p "$product" \
  '"secobserve: \($p)/\($u): \(.observations_new // 0) new, \(.observations_updated // 0) updated, \(.observations_resolved // 0) resolved"' 2>/dev/null \
  || echo "secobserve: imported $upload_name into $product"
