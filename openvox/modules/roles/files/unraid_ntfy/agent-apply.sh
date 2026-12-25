#!/usr/bin/env bash
# Sets NTFY_TOKEN in Unraid's ntfy notification agent from the header copy
# on nas. awk reads the token from the file and rewrites only that line;
# cat > keeps the file (on the FAT flash) in place.
set -euo pipefail
TARGET="nas-mgmt"
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_HEADER="/etc/ntfy-tokens/nas.header"
REMOTE_HEADER="/mnt/user/appdata/homelab/ntfy/nas.header"
AGENT="/boot/config/plugins/dynamix/notifications/agents/ntfy.sh.sh"

[ -s "$LOCAL_HEADER" ] || exit 0

ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "$TARGET" "
  [ -f $AGENT ] || exit 0
  tmp=\$(mktemp)
  awk 'NR == FNR { sub(/^Authorization: Bearer /, \"\"); t = \$0; next }
       /^NTFY_TOKEN=/ { print \"NTFY_TOKEN=\\\"\" t \"\\\"\"; next } { print }' $REMOTE_HEADER $AGENT > \"\$tmp\"
  cat \"\$tmp\" > $AGENT && rm -f \"\$tmp\"
"
"$DIR/agent-check.sh"
echo "ntfy token set in Unraid's ntfy agent"
