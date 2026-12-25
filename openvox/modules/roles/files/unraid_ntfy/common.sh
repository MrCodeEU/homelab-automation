# Shared by the unraid_ntfy apply/check scripts (roles::unraid_ntfy_proxy).
TARGET="nas-mgmt"
LOCAL_HEADER="/etc/ntfy-tokens/nas.header"
REMOTE_DIR="/mnt/user/appdata/homelab/ntfy"
REMOTE_HEADER="$REMOTE_DIR/nas.header"
# auto-media-sort runs as 99:100 (nobody:users) and cannot read the root-only
# copy; it gets its own directory, mounted read-only into the container
# (services/auto-media-sort/docker-compose.yml).
MEDIA_SORT_DIR="$REMOTE_DIR/auto-media-sort"
AGENT="/boot/config/plugins/dynamix/notifications/agents/ntfy.sh.sh"
SSH_OPTS=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new)

# The token: an empty header means no eyaml key yet, nothing to install.
have_token() { [ -s "$LOCAL_HEADER" ]; }

# Runs on nas: exits 0 when the agent's NTFY_TOKEN equals the token in the
# header copy, or when the agent is not set up. Reads the token from the
# file, never from the command line.
AGENT_CHECK='[ -f '"$AGENT"' ] || exit 0
awk '\''NR == FNR { sub(/^Authorization: Bearer /, ""); t = $0; next }
     /^NTFY_TOKEN=/ { v = $0; sub(/^NTFY_TOKEN="?/, "", v); sub(/"$/, "", v); ok = (v == t && t != "") }
     END { exit !ok }'\'' '"$REMOTE_HEADER"' '"$AGENT"
