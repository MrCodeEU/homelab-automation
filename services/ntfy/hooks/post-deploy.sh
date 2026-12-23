#!/usr/bin/env bash
# ntfy's users, grants and tokens are declarative (NTFY_AUTH_* in .env,
# roles::ntfy_auth): ntfy creates them on start and deletes declared entries
# that left the config. Grants made with the `ntfy access` CLI (this hook
# made one per topic for the anonymous user until 2026-12-23) are not
# declared and would stay forever, so this hook deletes every anonymous
# grant that ntfy does not mark "(server config)". Safe to re-run on every
# apply (services_common/post-deploy-hook.sh).
set -euo pipefail

# `docker compose up -d` (compose-deploy.sh) only recreates a container when
# the compose config itself changes (image, env, labels) - it does not hash
# bind-mounted file *content*, so a server.yml edit alone never reaches the
# running process. Confirmed live 2026-09-02: auth-default-access: deny-all
# shipped and this hook's grants ran, but the container was still serving
# the old (fully open) config until restarted by hand. Restart here when
# server.yml differs from the one ntfy was last restarted with (stamp, as
# in the ziti-router hook), not on every deploy: each restart drops every
# open subscription.
stamp=.config-restarted.sha256
want=$(sha256sum server.yml | cut -d' ' -f1)
if [ "$(cat "$stamp" 2>/dev/null)" != "$want" ]; then
  docker restart ntfy >/dev/null
  printf '%s\n' "$want" >"$stamp"
  echo "ntfy: server.yml changed - restarted"
else
  echo "ntfy: server.yml unchanged - not restarted"
fi
for attempt in $(seq 1 30); do
  if docker exec ntfy ntfy user list >/dev/null 2>&1; then
    break
  fi
  if [ "$attempt" -eq 30 ]; then
    echo "FAILED: ntfy is not answering." >&2
    exit 1
  fi
  sleep 1
done

# `ntfy user list` prints one block per user; in the anonymous user's block
# ("user * ...") a grant line looks like
#   - read-write access to topic home (server config)
# and lacks the suffix when it came from the CLI.
stale=$(docker exec ntfy ntfy user list 2>&1 | awk '
  /^user /            { anon = ($2 == "*") ; next }
  anon && /access to topic / && !/\(server config\)/ {
    sub(/.*access to topic /, ""); print $1
  }')
for topic in $stale; do
  docker exec ntfy ntfy access --reset everyone "$topic" >/dev/null
  echo "ntfy: removed the undeclared anonymous grant on topic '${topic}'"
done
echo "ntfy: users: $(docker exec ntfy ntfy user list 2>&1 | grep -c '^user ')"
