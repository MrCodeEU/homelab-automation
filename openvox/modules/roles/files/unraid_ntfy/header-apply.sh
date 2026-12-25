#!/usr/bin/env bash
# Copies nuc's /etc/ntfy-tokens/nas.header to the array on nas (root only).
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
have_token || { echo "no ntfy token for nas in nuc's eyaml - nothing to install"; exit 0; }
ssh "${SSH_OPTS[@]}" "$TARGET" "mkdir -p $REMOTE_DIR && chmod 700 $REMOTE_DIR"
scp -q -o StrictHostKeyChecking=accept-new "$LOCAL_HEADER" "$TARGET:$REMOTE_HEADER"
ssh "${SSH_OPTS[@]}" "$TARGET" "chmod 600 $REMOTE_HEADER"
echo "ntfy header installed on nas"
