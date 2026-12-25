#!/usr/bin/env bash
# Copies nuc's /etc/ntfy-tokens/nas.header to the array on nas: a root-only
# copy for the scripts and the Unraid agent, and one auto-media-sort can read.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
have_token || { echo "no ntfy token for nas in nuc's eyaml - nothing to install"; exit 0; }
ssh "${SSH_OPTS[@]}" "$TARGET" "mkdir -p $REMOTE_DIR && chmod 700 $REMOTE_DIR"
scp -q -o StrictHostKeyChecking=accept-new "$LOCAL_HEADER" "$TARGET:$REMOTE_HEADER"
ssh "${SSH_OPTS[@]}" "$TARGET" "chmod 600 $REMOTE_HEADER
  mkdir -p $MEDIA_SORT_DIR
  install -o 99 -g 100 -m 0400 $REMOTE_HEADER $MEDIA_SORT_DIR/ntfy.header
  chown 99:100 $MEDIA_SORT_DIR && chmod 0500 $MEDIA_SORT_DIR"
echo "ntfy header installed on nas"
