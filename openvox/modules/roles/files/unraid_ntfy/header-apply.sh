#!/usr/bin/env bash
# Copies nuc's /etc/ntfy-tokens/nas.header to the array on nas (the Unraid
# root is tmpfs): a root-only copy for the scripts and the Unraid agent, and
# one that auto-media-sort (99:100) can read.
set -euo pipefail
TARGET="nas-mgmt"
LOCAL_HEADER="/etc/ntfy-tokens/nas.header"
REMOTE_DIR="/mnt/user/appdata/homelab/ntfy"
MEDIA_SORT_DIR="$REMOTE_DIR/auto-media-sort"

if [ ! -s "$LOCAL_HEADER" ]; then
  echo "no ntfy token for nas in nuc's eyaml - nothing to install"
  exit 0
fi

ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "$TARGET" \
  "mkdir -p $REMOTE_DIR && chmod 700 $REMOTE_DIR"
scp -q -o StrictHostKeyChecking=accept-new "$LOCAL_HEADER" "$TARGET:$REMOTE_DIR/nas.header"
ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "$TARGET" "
  chmod 600 $REMOTE_DIR/nas.header
  mkdir -p $MEDIA_SORT_DIR
  install -o 99 -g 100 -m 0400 $REMOTE_DIR/nas.header $MEDIA_SORT_DIR/ntfy.header
  chown 99:100 $MEDIA_SORT_DIR && chmod 0500 $MEDIA_SORT_DIR
"
echo "ntfy header installed on nas"
