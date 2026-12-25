#!/usr/bin/env bash
# Exits 0 when nas has the same header as nuc, or nuc has no token yet.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
have_token || exit 0
ssh "${SSH_OPTS[@]}" "$TARGET" "cat $REMOTE_HEADER 2>/dev/null" | cmp -s - "$LOCAL_HEADER"
