#!/usr/bin/env bash
# SecObserve's counterpart of dd-close-stale.sh: an image that moved to a new
# tag, or a removed container, keeps its last upload - and with it its
# observations - open forever. For every product in the group, every upload
# name with the prefix that this run did not produce gets an empty report
# under the same name, which resolves its observations (SecObserve keys
# resolution by product + upload name, see so-import.sh).
#
# The keep file lists "<product>\t<upload name>" for every target of this
# run, including skipped or failed ones, so a transient problem never hides
# findings. Names whose last upload left nothing open are skipped, so a
# stale name costs one upload, not one per night.
#
# Usage: so-close-stale.sh --group nas --prefix trivy- --keep-file keep.tsv \
#          --empty-report empty.cdx.json
# Env:   SO_URL, SO_ENV_FILE, SO_JWT_FILE (see so-lib.sh)
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=so-lib.sh
. "$script_dir/so-lib.sh"

group="" prefix="" keep="" empty=""
while [ $# -gt 0 ]; do
  case "$1" in
    --group) group="$2"; shift 2 ;;
    --prefix) prefix="$2"; shift 2 ;;
    --keep-file) keep="$2"; shift 2 ;;
    --empty-report) empty="$2"; shift 2 ;;
    *) echo "so-close-stale: unknown argument: $1" >&2; exit 2 ;;
  esac
done
for var in group prefix keep empty; do
  if [ -z "${!var}" ]; then
    echo "so-close-stale: --${var} is required" >&2
    exit 2
  fi
done

so_login
group_id=$(so_find product_groups "$group" | jq -r '.id // empty')
if [ -z "$group_id" ]; then
  echo "so-close-stale: no product group $group, nothing to close"
  exit 0
fi

failed=0 closed=0
host="${group% host}"
products=$(so_api GET "/api/products/?product_group=$group_id&page_size=1000" \
  | jq -r '.results[] | "\(.id)\t\(.name)"')
while IFS=$'\t' read -r product_id product; do
  [ -n "$product_id" ] || continue
  checks=$(curl -sS --fail-with-body --max-time 60 -G "$SO_URL/api/vulnerability_checks/" \
      -H @<(so_auth) --data-urlencode "product=$product_id" \
      --data-urlencode "filename=$prefix" --data-urlencode page_size=1000 \
    | jq -r --arg p "$prefix" '.results[]
        | select(.filename | startswith($p))
        | select(((.last_import_observations_new // 0) + (.last_import_observations_updated // 0)) > 0)
        | .filename') || { failed=$((failed + 1)); continue; }
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    # so-import.sh may have stored the upload under <project>-<host>.
    if grep -qxF "$product"$'\t'"$name" "$keep" \
        || grep -qxF "${product%-"$host"}"$'\t'"$name" "$keep"; then
      continue
    fi
    echo "secobserve: $product/$name was not scanned this run, resolving it"
    if "$script_dir/so-import.sh" --file "$empty" --product "$product" --upload-name "$name"; then
      closed=$((closed + 1))
    else
      failed=$((failed + 1))
    fi
  done <<< "$checks"
done <<< "$products"

echo "secobserve: resolved $closed stale upload(s) in $group"
[ "$failed" -eq 0 ]
