#!/usr/bin/env bash
set -euo pipefail

SERVICE_PATH="${2:-$(pwd)}"
RUNNER_SECRET="${FORGEJO_RUNNER_SECRET:-}"

# roles/backup's fresh-install restore runs before Docker Services brings
# any container up at all (see roles/backup/tasks/main.yml - backup runs
# before services in the play), so its restore_post_hook's psql import
# fails there: forgejo-db doesn't exist yet to docker exec into. The
# file-level restore still succeeds though (plain rclone, no container
# needed), leaving the dump sitting on disk unimported. A leftover dump
# file at this path only ever means "restore ran, import didn't" - finish
# it now that forgejo-db is actually up, before touching the runner.
FORGEJO_DUMP_FILE="/opt/backups/forgejo-dumps/forgejo.sql"
if [ -s "${FORGEJO_DUMP_FILE}" ]; then
  for i in $(seq 1 30); do
    docker exec forgejo-db pg_isready >/dev/null 2>&1 && break
    if [ "${i}" -eq 30 ]; then
      echo "FAILED: forgejo-db never became ready - dump left in place for the next deploy to retry."
      exit 1
    fi
    sleep 2
  done
  if ! docker exec -i forgejo-db sh -c 'psql -U "$POSTGRES_USER" "$POSTGRES_DB"' < "${FORGEJO_DUMP_FILE}"; then
    echo "FAILED: psql import failed - dump left in place for the next deploy to retry."
    exit 1
  fi
  rm -f "${FORGEJO_DUMP_FILE}"
  echo "Fresh-install restore dump imported into forgejo-db."
fi

if [[ ! "${RUNNER_SECRET}" =~ ^[0-9a-fA-F]{40}$ ]]; then
  echo "FAILED: FORGEJO_RUNNER_SECRET must be exactly 40 hexadecimal characters. Generate with: openssl rand -hex 20"
  exit 1
fi

for attempt in $(seq 1 60); do
  if curl -fsS http://127.0.0.1:3300/ >/dev/null 2>&1; then
    break
  fi

  if [ "${attempt}" -eq 60 ]; then
    echo "FAILED: Forgejo did not become ready on http://127.0.0.1:3300/."
    exit 1
  fi

  sleep 2
done

# Login through Authelia: the OAuth2 login source "authelia" (client
# "forgejo" in authelia_oidc_clients, common.yaml), created or updated on
# every deploy. Only group admins may use it, and they become Forgejo admins.
# Authelia already asks for the second factor, so Forgejo's own is skipped.
# The first login links to the existing account once (sign in with its
# password on the "link account" page). Without the secret it is left alone.
OIDC_SECRET="${FORGEJO_OIDC_CLIENT_SECRET:-}"
if [ -n "${OIDC_SECRET}" ]; then
  oauth_args=(
    --name authelia
    --provider openidConnect
    --key forgejo
    --secret "${OIDC_SECRET}"
    --auto-discover-url "https://auth.${DOMAIN:-mljr.eu}/.well-known/openid-configuration"
    --scopes openid --scopes profile --scopes email --scopes groups
    --skip-local-2fa
    --group-claim-name groups
    --admin-group admins
    --required-claim-name groups
    --required-claim-value admins
  )
  source_id="$(docker exec --user 1000:1000 forgejo-app forgejo admin auth list \
    | awk -F'\t' '$2 == "authelia" { print $1 }')"
  if [ -z "${source_id}" ]; then
    docker exec --user 1000:1000 forgejo-app forgejo admin auth add-oauth "${oauth_args[@]}" \
      || { echo "FAILED: adding the Authelia login source."; exit 1; }
    echo "Authelia login source added."
  else
    docker exec --user 1000:1000 forgejo-app forgejo admin auth update-oauth --id "${source_id}" "${oauth_args[@]}" \
      || { echo "FAILED: updating the Authelia login source."; exit 1; }
    echo "Authelia login source ${source_id} updated."
  fi
fi

# Pull mirrors of GitHub repositories, an independent copy should the GitHub
# account or a repository be lost (decision 2026-12-25, see
# docs/DEPLOY_AGENT.md "When GitHub is down"). GitHub stays the source and
# the deploy path; Forgejo pulls every hour. Created once, as public
# mirrors owned by mrcode; an existing repository of that name is left
# alone. Forgejo's CLI can create an API token but not delete one, so the
# token used for the creation is removed from the database right after.
FORGEJO_MIRROR_OWNER="mrcode"
FORGEJO_MIRRORS=(
  "https://github.com/MrCodeEU/homelab-automation.git"
)
for clone_url in "${FORGEJO_MIRRORS[@]}"; do
  repo_name="$(basename "${clone_url}" .git)"
  # In the database: the API needs a login (REQUIRE_SIGNIN_VIEW) and would
  # answer 403 for an existing repository as well as for a missing one.
  # psql substitutes :'o'/:'n' only in a query read from stdin, not -c.
  exists="$(printf '%s\n' "SELECT count(*) FROM repository WHERE owner_name = :'o' AND lower_name = lower(:'n');" \
    | docker exec -i forgejo-db sh -c 'psql -U "$POSTGRES_USER" "$POSTGRES_DB" -qtA -v o="$1" -v n="$2"' sh "${FORGEJO_MIRROR_OWNER}" "${repo_name}")" \
    || { echo "FAILED: looking up ${FORGEJO_MIRROR_OWNER}/${repo_name} in forgejo-db."; exit 1; }
  if [ "${exists}" != 0 ]; then
    continue
  fi
  token_name="mirror-provision-$(date +%s)"
  token="$(docker exec --user 1000:1000 forgejo-app forgejo admin user generate-access-token \
    --username "${FORGEJO_MIRROR_OWNER}" --token-name "${token_name}" --scopes write:repository --raw)" \
    || { echo "FAILED: creating a token to set up the ${repo_name} mirror."; exit 1; }
  body="$(jq -n --arg url "${clone_url}" --arg name "${repo_name}" --arg owner "${FORGEJO_MIRROR_OWNER}" \
    '{clone_addr: $url, repo_name: $name, repo_owner: $owner, mirror: true, mirror_interval: "1h", private: false, service: "git"}')"
  # The token goes to curl as a header file on a file descriptor, not argv.
  if curl -fsS -o /dev/null -X POST "http://127.0.0.1:3300/api/v1/repos/migrate" \
      -H @<(printf 'Authorization: token %s\n' "${token}") \
      -H 'Content-Type: application/json' --data "${body}"; then
    echo "Forgejo mirror ${FORGEJO_MIRROR_OWNER}/${repo_name} of ${clone_url} created."
  else
    mirror_failed=1
  fi
  unset token
  docker exec forgejo-db sh -c 'psql -U "$POSTGRES_USER" "$POSTGRES_DB" -qtAc "DELETE FROM access_token WHERE name = '"'${token_name}'"'"' >/dev/null \
    || echo "WARNING: could not delete the token ${token_name}; delete it in Forgejo's settings."
  if [ "${mirror_failed:-0}" = 1 ]; then
    echo "FAILED: creating the Forgejo mirror of ${clone_url}."
    exit 1
  fi
done

register_output="$(docker exec --user 1000:1000 forgejo-app forgejo forgejo-cli actions register \
  --name nuc-runner \
  --secret "${RUNNER_SECRET}" 2>&1)" || {
  echo "FAILED: Forgejo runner registration failed."
  printf '%s\n' "${register_output}" | sed -E 's/[0-9a-fA-F]{40}/<redacted-secret>/g'
  exit 1
}

runner_uuid="$(printf '%s\n' "${register_output}" | tail -n 1 | tr -d '\r\n')"

if [[ ! "${runner_uuid}" =~ ^[0-9a-fA-F-]{36}$ ]]; then
  echo "FAILED: Unexpected Forgejo runner UUID returned: ${runner_uuid}"
  exit 1
fi

mkdir -p "${SERVICE_PATH}/runner-data/.cache"
chmod 775 "${SERVICE_PATH}/runner-data/.cache"
chown -R 1000:1000 "${SERVICE_PATH}/runner-data"

# Written to a temp file first: the runner is restarted only when its
# config changed (or it is not running). This hook runs on every apply, and
# the unconditional restart recreated the runner on every nuc deploy (19
# times on 2026-12-19), killing any CI job in progress.
runner_config="${SERVICE_PATH}/runner-data/runner-config.yml"
new_config="$(mktemp "${SERVICE_PATH}/runner-data/.runner-config.XXXXXX")"
trap 'rm -f "${new_config}"' EXIT
cat > "${new_config}" <<EOF
log:
  level: info

runner:
  file: /data/.runner
  # One job per DinD daemon prevents concurrent workflows from inspecting or
  # mutating each other's containers, volumes, and build state.
  capacity: 1
  timeout: 3h
  insecure: false
  fetch_timeout: 5s
  fetch_interval: 2s
  labels:
    - docker:docker://ghcr.io/catthehacker/ubuntu:act-22.04
    - ubuntu-latest:docker://ghcr.io/catthehacker/ubuntu:act-22.04
    - self-hosted:docker://ghcr.io/catthehacker/ubuntu:act-22.04

cache:
  enabled: true
  dir: /data/.cache
  host: ""
  port: 0

container:
  network: ""
  privileged: false
  options:
  workdir_parent:
  valid_volumes: []
  docker_host: tcp://runner-dind:2375
  force_pull: false
  force_rebuild: false

host:
  workdir_parent:

server:
  connections:
    forgejo:
      url: http://forgejo:3000/
      uuid: ${runner_uuid}
      token: ${RUNNER_SECRET}
EOF

if cmp -s "${new_config}" "${runner_config}" \
    && [ "$(docker inspect -f '{{.State.Running}}' forgejo-runner 2>/dev/null)" = true ]; then
  echo "SUCCESS: Forgejo Actions runner nuc-runner (${runner_uuid}) registered, config unchanged, not restarted."
  exit 0
fi

chown 1000:1000 "${new_config}"
chmod 600 "${new_config}"
mv -f "${new_config}" "${runner_config}"

docker restart forgejo-runner >/dev/null
echo "SUCCESS: Forgejo Actions runner registered as nuc-runner (${runner_uuid}) and restarted."
