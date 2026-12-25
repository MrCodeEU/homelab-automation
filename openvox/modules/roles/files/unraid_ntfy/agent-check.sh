#!/usr/bin/env bash
# Exits 0 when Unraid's ntfy notification agent already uses the token, the
# agent is not set up, or nuc has no token yet. awk runs on nas and reads
# the token from the header copy, never from a command line.
set -euo pipefail
TARGET="nas-mgmt"
LOCAL_HEADER="/etc/ntfy-tokens/nas.header"
REMOTE_HEADER="/mnt/user/appdata/homelab/ntfy/nas.header"
AGENT="/boot/config/plugins/dynamix/notifications/agents/ntfy.sh.sh"

[ -s "$LOCAL_HEADER" ] || exit 0

ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "$TARGET" "
  [ -f $AGENT ] || exit 0
  awk 'NR == FNR { sub(/^Authorization: Bearer /, \"\"); t = \$0; next }
       /^NTFY_TOKEN=/ { v = \$0; sub(/^NTFY_TOKEN=\"?/, \"\", v); sub(/\"\$/, \"\", v); ok = (v == t && t != \"\") }
       END { exit !ok }' $REMOTE_HEADER $AGENT
"
