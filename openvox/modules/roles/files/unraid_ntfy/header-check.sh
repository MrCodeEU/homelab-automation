#!/usr/bin/env bash
# Exits 0 when nas has the same header as nuc (the root-only copy and the
# auto-media-sort copy), or nuc has no token yet.
set -euo pipefail
TARGET="nas-mgmt"
LOCAL_HEADER="/etc/ntfy-tokens/nas.header"
REMOTE_DIR="/mnt/user/appdata/homelab/ntfy"
# auto-media-sort runs as 99:100 (nobody:users) and cannot read the root-only
# copy; it gets its own directory, mounted read-only into the container
# (services/auto-media-sort/docker-compose.yml).
MEDIA_SORT_DIR="$REMOTE_DIR/auto-media-sort"

[ -s "$LOCAL_HEADER" ] || exit 0

ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "$TARGET" \
  "cat $REMOTE_DIR/nas.header 2>/dev/null" | cmp -s - "$LOCAL_HEADER"
ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "$TARGET" \
  "cat $MEDIA_SORT_DIR/ntfy.header 2>/dev/null" | cmp -s - "$LOCAL_HEADER"
# shellcheck disable=SC2029 # the paths are meant to expand here, on nuc
ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "$TARGET" \
  "[ \"\$(stat -c %u:%g:%a $MEDIA_SORT_DIR $MEDIA_SORT_DIR/ntfy.header 2>/dev/null | tr '\n' ' ')\" = '99:100:500 99:100:400 ' ]"
