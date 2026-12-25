#!/usr/bin/env bash
# Exits 0 when nas has the same header as nuc (root copy and the
# auto-media-sort copy), or nuc has no token yet.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
have_token || exit 0
ssh "${SSH_OPTS[@]}" "$TARGET" "cat $REMOTE_HEADER 2>/dev/null" | cmp -s - "$LOCAL_HEADER"
ssh "${SSH_OPTS[@]}" "$TARGET" "cat $MEDIA_SORT_DIR/ntfy.header 2>/dev/null" | cmp -s - "$LOCAL_HEADER"
ssh "${SSH_OPTS[@]}" "$TARGET" \
  "[ \"\$(stat -c %u:%g:%a $MEDIA_SORT_DIR $MEDIA_SORT_DIR/ntfy.header 2>/dev/null | tr '\n' ' ')\" = '99:100:500 99:100:400 ' ]"
