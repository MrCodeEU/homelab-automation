#!/usr/bin/env bash
# Sets NTFY_TOKEN in Unraid's ntfy agent from the header copy on nas. awk
# reads the token from the file and rewrites only that line; cat > keeps the
# file (on the FAT flash) in place.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
have_token || exit 0
ssh "${SSH_OPTS[@]}" "$TARGET" "[ -f $AGENT ] || exit 0
  tmp=\$(mktemp)
  awk 'NR == FNR { sub(/^Authorization: Bearer /, \"\"); t = \$0; next }
       /^NTFY_TOKEN=/ { print \"NTFY_TOKEN=\\\"\" t \"\\\"\"; next } { print }' $REMOTE_HEADER $AGENT > \"\$tmp\"
  cat \"\$tmp\" > $AGENT && rm -f \"\$tmp\""
ssh "${SSH_OPTS[@]}" "$TARGET" "$AGENT_CHECK"
echo "ntfy token set in Unraid's ntfy agent"
