#!/usr/bin/env bash
# The break-glass SSH alert (services/grafana/provisioning/alerting/
# breakglass.yml) matches sshd's log by key fingerprint. Fail when its
# fingerprint list differs from the keys in breakglass_pubkeys
# (openvox/data/common.yaml), so adding or revoking a key cannot silently
# leave a key unalerted.
set -euo pipefail
export LC_ALL=C
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
rule="$root/services/grafana/provisioning/alerting/breakglass.yml"
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

awk '/^breakglass_pubkeys:/ { f = 1; next }
     f && /^  - / { sub(/^  - "/, ""); sub(/"$/, ""); print; next }
     f { exit }' "$root/openvox/data/common.yaml" > "$tmp"
want="$(ssh-keygen -lf "$tmp" | awk '{ sub(/^SHA256:/, "", $2); print $2 }' | sort)"
have="$(sed -n '/BEGIN breakglass fingerprints/,/END breakglass fingerprints/p' "$rule" \
  | grep -o 'SHA256:([^)]*)' | sed 's/^SHA256:(//; s/)$//' | tr '|' '\n' | sort)"

if [ -z "$want" ]; then
  echo "check-breakglass-alert: no keys found in breakglass_pubkeys" >&2
  exit 1
fi
if [ "$want" != "$have" ]; then
  echo "check-breakglass-alert: breakglass.yml fingerprints differ from breakglass_pubkeys" >&2
  diff <(echo "$want") <(echo "$have") >&2 || true
  exit 1
fi
echo "Break-glass alert covers all $(echo "$want" | wc -l) break-glass keys."
