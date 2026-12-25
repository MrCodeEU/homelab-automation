#!/usr/bin/env bash
# Keeps SecObserve's product groups and products in line with the repo:
# roles::vuln_scan renders the wanted state from hiera (groups) and the
# services catalog (one product per catalog entry on a scanned host) into a
# JSON file, and this creates what is missing and corrects descriptions and
# group membership. It never deletes: products of removed services keep
# their history until someone deletes them in the UI.
#
# `check` exits 1 when something would change (the exec's unless), `apply`
# changes it. Products the importer created on its own (compose projects
# without a catalog entry) are left alone.
#
# Product rules (roles::vuln_scan::secobserve_rules) are created or
# corrected the same way and then applied to their product's findings.
#
# Usage: so-provision.sh check|apply <wanted.json>
#   {"groups":   {"<name>": "<description>"},
#    "products": {"<name>": {"group": "<group>", "description": "<text>"}},
#    "rules":    {"<name>": {"product": "<product>", "<field>": "<value>"}}}
# Env:   SO_URL, SO_ENV_FILE (see so-lib.sh)
set -euo pipefail

# shellcheck source-path=SCRIPTDIR source=so-lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/so-lib.sh"

mode="${1:-}" wanted="${2:-}"
case "$mode" in
  check|apply) ;;
  *) echo "usage: so-provision.sh check|apply <wanted.json>" >&2; exit 2 ;;
esac
if [ ! -r "$wanted" ]; then
  echo "so-provision: cannot read $wanted" >&2
  exit 2
fi

so_login
drift=0

# $1 what, $2 message: in check mode count it, in apply mode say it.
change() {
  drift=$((drift + 1))
  if [ "$mode" = check ]; then
    echo "so-provision: would $2" >&2
    return 1
  fi
  echo "so-provision: $2"
}

declare -A group_ids=()
while IFS=$'\t' read -r name; do
  [ -n "$name" ] || continue
  want=$(jq -r --arg n "$name" '.groups[$n]' "$wanted")
  have=$(so_find product_groups "$name")
  if [ -z "$have" ]; then
    change group "create product group $name" || continue
    group_ids[$name]=$(so_ensure_group "$name")
    have=$(so_find product_groups "$name")
  fi
  group_ids[$name]=$(jq -r .id <<< "$have")
  if [ "$(jq -r '.description // ""' <<< "$have")" != "$want" ]; then
    change group "describe product group $name" || continue
    jq -n --arg d "$want" '{description: $d}' \
      | so_api PATCH "/api/product_groups/${group_ids[$name]}/" >/dev/null
  fi
done < <(jq -r '.groups | keys[]' "$wanted")

while IFS= read -r name; do
  [ -n "$name" ] || continue
  group=$(jq -r --arg n "$name" '.products[$n].group' "$wanted")
  want=$(jq -r --arg n "$name" '.products[$n].description' "$wanted")
  have=$(so_find products "$name")
  if [ -z "$have" ]; then
    change product "create product $name in $group" || continue
    so_ensure_product "$name" "$group" >/dev/null
    have=$(so_find products "$name")
  fi
  id=$(jq -r .id <<< "$have")
  group_id="${group_ids[$group]:-}"
  if [ -z "$group_id" ]; then
    group_id=$(so_find product_groups "$group" | jq -r '.id // empty')
  fi
  patch='{}'
  if [ "$(jq -r '.description // ""' <<< "$have")" != "$want" ]; then
    patch=$(jq -c --arg d "$want" '. + {description: $d}' <<< "$patch")
  fi
  if [ -n "$group_id" ] && [ "$(jq -r '.product_group // ""' <<< "$have")" != "$group_id" ]; then
    patch=$(jq -c --argjson g "$group_id" '. + {product_group: $g}' <<< "$patch")
  fi
  if [ "$patch" != '{}' ]; then
    change product "update product $name ($(jq -r 'keys | join(", ")' <<< "$patch"))" || continue
    so_api PATCH "/api/products/$id/" <<< "$patch" >/dev/null
  fi
done < <(jq -r '.products | keys[]' "$wanted")

# Product rules, matched by name within their product. Only the fields the
# repo sets are compared, so settings changed in the UI on other fields
# stay. Rules the repo does not list are left alone.
declare -A rule_products=()
while IFS= read -r name; do
  [ -n "$name" ] || continue
  product=$(jq -r --arg n "$name" '.rules[$n].product' "$wanted")
  product_id=$(so_find products "$product" | jq -r '.id // empty')
  if [ -z "$product_id" ]; then
    # In check mode the product may only be created by apply.
    change rule "create rule $name in $product" || continue
    echo "so-provision: rule $name: product $product does not exist" >&2
    exit 1
  fi
  want=$(jq -c --arg n "$name" --argjson p "$product_id" \
    '.rules[$n] | del(.product) + {name: $n, product: $p, enabled: true}' "$wanted")
  have=$(so_api GET "/api/product_rules/?product=$product_id&page_size=100" \
    | jq -c --arg n "$name" '[.results[] | select(.name == $n)][0] // empty')
  if [ -z "$have" ]; then
    change rule "create rule $name in $product" || continue
    so_api POST /api/product_rules/ <<< "$want" >/dev/null
  else
    patch=$(jq -c --argjson h "$have" \
      'with_entries(select(.key as $k | $h[$k] != .value))' <<< "$want")
    [ "$patch" != '{}' ] || continue
    change rule "update rule $name in $product ($(jq -r 'keys | join(", ")' <<< "$patch"))" || continue
    so_api PATCH "/api/product_rules/$(jq -r .id <<< "$have")/" <<< "$patch" >/dev/null
  fi
  rule_products[$product_id]=1
done < <(jq -r '(.rules // {}) | keys[]' "$wanted")

# A new or changed rule applies to existing findings only from the next
# import on; apply it now.
for product_id in "${!rule_products[@]}"; do
  so_api POST "/api/products/$product_id/apply_rules/" <<< '{}' >/dev/null
done

if [ "$mode" = check ]; then
  [ "$drift" -eq 0 ]
else
  echo "so-provision: $drift change(s)"
fi
