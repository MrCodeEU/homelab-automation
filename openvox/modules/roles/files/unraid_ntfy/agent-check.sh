#!/usr/bin/env bash
# Exits 0 when Unraid's ntfy agent already uses the token, the agent is not
# set up, or nuc has no token yet.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/common.sh"
have_token || exit 0
ssh "${SSH_OPTS[@]}" "$TARGET" "$AGENT_CHECK"
