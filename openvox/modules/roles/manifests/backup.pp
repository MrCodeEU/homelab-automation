# Host-local backup role - rclone to pCloud (primary) plus best-effort
# on-prem (ugreen) and semi-offsite push-only (WD MyCloud) legs. Logic-
# ported from ansible/roles/backup; no already-applied spot reference
# exists for this role (spot only ported backup-remote-key and
# backup-dashboard, not the host-local backup role itself), so this was
# derived directly from the Ansible role per the user's standing
# instruction to treat ansible/ as the source of truth.
#
# Scope decisions vs. the Ansible role (both deliberate, both discussed
# with the user as part of this port):
#   - ntfy push notifications are not ported: secrets.ntfy is not
#     currently defined in the vault either, so Ansible's own
#     send_notification() already falls back to log-only on every real
#     host today. Wiring a second notification channel with zero live
#     config to validate against isn't worth the added surface; the
#     log-only path here matches current production behavior exactly.
#   - The Docker-volume auto-detect task (`detected_volumes`) is dropped:
#     in the Ansible role it only ever feeds one cosmetic debug line, it
#     never drives which volumes actually get backed up (that's always
#     backup_host_service_configs), so it has no behavioral effect to
#     preserve.
#   - "auto-restore on fresh install" is not ported: both hosts this role
#     targets (mljr, nuc) are long-running and already carry
#     .homelab-initialized, so that branch is dead code on every real
#     target today and isn't safely testable without staging an actual
#     fresh host. restore.sh itself is still fully deployed and callable
#     by hand for disaster recovery - see the DR runbook - only the
#     automatic trigger-on-first-boot path is out of scope here.
#   - The backup-to-ugreen SSH keypair (ansible/roles/backup-remote-key)
#     is not re-generated here - it already exists on disk on every real
#     target (Ansible deployed it there already, `regenerate: never`) and
#     this role only ever reads it. Same reasoning as
#     roles::unraid_backup_proxy's identical note.
#
# $services selects the subset of $backup_service_configs this host
# backs up (mirrors Ansible's per-host filter over the `services` list -
# see site.pp for each host's actual set).
class roles::backup (
  Array[String] $services       = [],
  String        $local_path     = '/opt/backups',
  # Optional: bind-mount $local_path from this directory (a systemd mount
  # unit), so the staging copies live on a bigger disk while every hook and
  # path keeps using $local_path. nuc: its root disk is 70 GB and the staging
  # outgrew it, md127 has ~780 GB free.
  Optional[String] $local_path_bind_source = undef,
  String        $base_path      = '/opt',
  String        $rclone_config_path = '/root/.config/rclone',
  String        $remote_name    = 'pcloud',
  # The [ugreen] SFTP remote: the host's Ziti proxy on 127.0.0.1:2422
  # (backup-sftp-ugreen, ziti/tofu/backup-sftp.tf), where ugreen's real
  # sshd answers, so its host key is pinned (backup_sftp_ugreen_hostkey in
  # common.yaml). The tailnet default (100.100.10.4:22) went with Phase 5.
  String        $ugreen_host    = '127.0.0.1',
  Integer       $ugreen_port    = 2422,
  String        $ugreen_hostkey = lookup('backup_sftp_ugreen_hostkey', { 'default_value' => '' }),
  # Role default in ansible/roles/backup is "homelab-backup/{{ inventory_hostname }}"
  # (per-host); real production overrides this globally in
  # ansible/inventory/group_vars/all/all.yml to one shared flat path
  # across every host - matching that live value here, not the dormant
  # role default, per the same "match reality, not the stale role
  # default" precedent as roles::mailcow's http_port.
  String        $remote_path    = 'homelab-backups',
  String        $backup_schedule = '*-*-* 03:00:00',
  String        $verification_integrity_schedule = 'Sun *-*-* 04:30:00',
  String        $verification_restore_schedule = 'Sun *-*-01..07 08:30:00',
  # Real restore checks run by the monthly "restore" verification, always
  # filtered to services/volumes in this host's backup contract. Postgres:
  # the dump is fetched from the remote (so the offsite copy is what gets
  # proven), loaded into a throwaway container with no network, and must
  # yield user tables. A dump over max_restore_mib is only checked for its
  # header, its end marker and its age (mail-archiver is multi-GiB).
  Hash          $verification_restore_postgres = {
    'forgejo'       => { 'dump' => 'forgejo-dumps/forgejo.sql', 'image' => 'postgres:18.6-alpine' },
    'secobserve'    => { 'dump' => 'secobserve-dumps/secobserve.sql', 'image' => 'postgres:18.6-alpine' },
    'nocturne'      => { 'dump' => 'nocturne-dumps/nocturne.sql', 'image' => 'postgres:18.6-alpine' },
    'umami'         => { 'dump' => 'umami-dumps/umami.sql', 'image' => 'postgres:18.6-alpine' },
    'mail-archiver' => { 'dump' => 'mail-archiver-dumps/mail-archiver.sql', 'image' => 'postgres:18.6-alpine' },
    'sure'          => { 'dump' => 'sure-dumps/sure.sql', 'image' => 'postgres:16' },
  },
  # MariaDB dumps (mailcow): same idea, restored into a throwaway mariadb.
  # companions are files saved next to the dump that must also exist (and
  # a .rdb must start with the REDIS magic).
  Hash          $verification_restore_mariadb = {
    'mailcow' => {
      'dump'       => 'mailcow-dumps/mailcow.sql',
      'image'      => 'mariadb:10.11',
      'database'   => 'mailcow',
      'companions' => ['mailcow-dumps/mailcow.conf', 'mailcow-dumps/redis-dump.rdb'],
    },
  },
  # SQLite volumes: copied back from the remote and PRAGMA integrity_check
  # run on every *.db / *.sqlite file inside.
  Array[String] $verification_restore_sqlite_volumes = ['kuma_uptime-kuma-sqlite', 'glucava-data'],
  Integer       $verification_restore_max_mib = 1024,
  Integer       $verification_dump_max_age_hours = 72,
  Boolean       $history_enabled = false,
  String        $history_remote_path = 'homelab-backups-history',
  Integer       $history_daily = 14,
  Integer       $history_weekly = 8,
  Integer       $history_monthly = 12,
  String        $ntfy_url = 'https://ntfy.mljr.eu/homelab-health',
  String        $verification_ntfy_url = 'https://ntfy.mljr.eu/homelab-health',
  Integer       $retention_days = 30,
  String        $item_timeout   = '40m',
  Integer       $transfers      = 8,
  Integer       $checkers       = 16,
  String        $bwlimit        = '',
  String        $cpu_quota      = '',
  # This is only ever used for the UGREEN_REMOTE path segment (the
  # directory backup-remote-target already authorized on ugreen for this
  # host - see ansible/roles/backup-remote-key). It must match Ansible's
  # inventory_hostname exactly ('mljr', 'nuc'), NOT the box's real OS
  # hostname: mljr's actual $facts['networking']['hostname'] is its VPS
  # provider's default ('vmi2945702'), which would silently start writing
  # the on-prem leg to a brand new, never-authorized ugreen directory
  # instead of the one Ansible has used all along. Caught by diffing this
  # role's noop-rendered backup.sh against the real deployed one before
  # ever applying for real - see the migration memory for the full story.
  String        $hostname       = $facts['networking']['hostname'],
  # age public key (age1...) for services with 'sensitive_paths'; the
  # private key exists only in Bitwarden (docs/ZITI_DR.md). Without it
  # those services' backups fail instead of uploading in the clear.
  String        $sensitive_age_recipient = '',
) {

  $pcloud_token      = Sensitive(lookup('vault_pcloud_token', { 'default_value' => '' }))
  $wd_cloud_user     = Sensitive(lookup('vault_wd_cloud_user', { 'default_value' => 'admin' }))
  $wd_cloud_password = Sensitive(lookup('vault_wd_cloud_password', { 'default_value' => '' }))

  # ==========================================================================
  # Per-service backup definitions - mirrors ansible/roles/backup's
  # backup_service_configs default exactly (defaults/main.yml). Hook
  # scripts use unquoted heredocs (@(TAG), no quotes around the tag) so
  # their bash $VAR / ${VAR} reads pass through completely literally -
  # see the authelia role's commit history for why that distinction
  # matters (a quoted tag is interpolating and silently eats bare $2-style
  # tokens).
  # ==========================================================================
  $mailcow_pre_hook = @(MAILCOW_PRE)
    cd /opt/mailcow-dockerized && \
    set -a && . ./mailcow.conf && set +a && \
    mkdir -p /opt/backups/mailcow-dumps && \
    chmod 700 /opt/backups/mailcow-dumps && \
    docker compose exec -T mysql-mailcow mysqldump -u"$DBUSER" -p"$DBPASS" "$DBNAME" > /opt/backups/mailcow-dumps/mailcow.sql && \
    { { install -m 600 mailcow.conf /opt/backups/mailcow-dumps/mailcow.conf && \
        docker compose exec -T redis-mailcow redis-cli -a "$REDISPASS" --no-auth-warning save > /dev/null && \
        docker cp "$(docker compose ps -q redis-mailcow)":/data/dump.rdb /opt/backups/mailcow-dumps/redis-dump.rdb && \
        chmod 600 /opt/backups/mailcow-dumps/redis-dump.rdb; \
        } || echo "WARN: mailcow.conf / redis dump not captured (DKIM keys live in redis)" >&2; }
    | MAILCOW_PRE

  $forgejo_pre_hook = @(FORGEJO_PRE)
    mkdir -p /opt/backups/forgejo-dumps && \
    docker exec forgejo-db sh -c 'pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"' \
      > /opt/backups/forgejo-dumps/forgejo.sql
    | FORGEJO_PRE

  $forgejo_restore_hook = @(FORGEJO_RESTORE)
    for i in $(seq 1 30); do
      docker exec forgejo-db pg_isready > /dev/null 2>&1 && break
      sleep 2
    done
    docker exec -i forgejo-db sh -c 'psql -U "$POSTGRES_USER" "$POSTGRES_DB"' \
      < /opt/backups/forgejo-dumps/forgejo.sql
    | FORGEJO_RESTORE

  $mailarchiver_pre_hook = @(MAILARCHIVER_PRE)
    mkdir -p /opt/backups/mail-archiver-dumps && \
    docker exec mail-archiver-db sh -c 'pg_dump -U mailuser MailArchiver' \
      > /opt/backups/mail-archiver-dumps/mail-archiver.sql
    | MAILARCHIVER_PRE

  $mailarchiver_restore_hook = @(MAILARCHIVER_RESTORE)
    for i in $(seq 1 30); do
      docker exec mail-archiver-db pg_isready > /dev/null 2>&1 && break
      sleep 2
    done
    docker exec -i mail-archiver-db psql -U mailuser MailArchiver \
      < /opt/backups/mail-archiver-dumps/mail-archiver.sql
    | MAILARCHIVER_RESTORE

  $umami_pre_hook = @(UMAMI_PRE)
    mkdir -p /opt/backups/umami-dumps && \
    docker exec umami-db sh -c 'pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"' \
      > /opt/backups/umami-dumps/umami.sql
    | UMAMI_PRE

  $umami_restore_hook = @(UMAMI_RESTORE)
    for i in $(seq 1 30); do
      docker exec umami-db pg_isready > /dev/null 2>&1 && break
      sleep 2
    done
    docker exec -i umami-db sh -c 'psql -U "$POSTGRES_USER" "$POSTGRES_DB"' \
      < /opt/backups/umami-dumps/umami.sql
    | UMAMI_RESTORE

  $sure_pre_hook = @(SURE_PRE)
    mkdir -p /opt/backups/sure-dumps && \
    docker exec sure-db sh -c 'pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"' \
      > /opt/backups/sure-dumps/sure.sql
    | SURE_PRE

  $sure_restore_hook = @(SURE_RESTORE)
    for i in $(seq 1 30); do
      docker exec sure-db pg_isready > /dev/null 2>&1 && break
      sleep 2
    done
    docker exec -i sure-db sh -c 'psql -U "$POSTGRES_USER" "$POSTGRES_DB"' \
      < /opt/backups/sure-dumps/sure.sql
    | SURE_RESTORE

  # VictoriaMetrics merges its parts all the time, so an rsync of the live
  # volume can catch a part as it is deleted ("file has vanished", rsync exit
  # 24: the grafana backup failed on 2026-12-22). Back up one of its
  # snapshots instead (hard links, instant, immutable), mounted read-only at
  # a fixed path so it syncs like any other path, without a 16 GB staging
  # copy on nuc's small root disk. A snapshot's data/{small,big,indexdb} are
  # relative symlinks to <volume>/data/<x>/snapshots/<name>, so the path is a
  # small tmpfs with those three directories bind-mounted into it.
  # The directory exists only while it is mounted: an empty one would make
  # rclone sync wipe the remote copy, a missing one only fails this item.
  # The snapshot name is kept in a state file, so a crashed run's snapshot is
  # deleted by the next run.
  $vm_snapshot_pre_hook = @(VM_SNAPSHOT_PRE)
    set -eu
    mnt=/opt/backups/victoriametrics-snapshot
    state=/opt/backups/.victoriametrics-snapshot-name
    vm=http://127.0.0.1:19090
    if mountpoint -q "$mnt"; then umount -R "$mnt"; fi
    rmdir "$mnt" 2>/dev/null || true
    if [ -s "$state" ]; then
      curl -fsS -m 60 -X POST "$vm/snapshot/delete?snapshot=$(cat "$state")" > /dev/null || true
      rm -f "$state"
    fi
    vol=$(docker volume inspect -f '{{.Mountpoint}}' victoriametrics-data)
    snap=$(curl -fsS -m 300 -X POST "$vm/snapshot/create" | jq -er .snapshot)
    printf '%s\n' "$snap" > "$state"
    mkdir "$mnt"
    mount -t tmpfs -o size=16m,mode=0700 vm-snapshot "$mnt" || { rmdir "$mnt"; exit 1; }
    {
      cp -a "$vol/snapshots/$snap/metadata" "$mnt/metadata" &&
      for part in small big indexdb; do
        mkdir -p "$mnt/data/$part" &&
        mount -o bind,ro "$vol/data/$part/snapshots/$snap" "$mnt/data/$part" || exit 1
      done
    } || { umount -R "$mnt"; rmdir "$mnt"; exit 1; }
    | VM_SNAPSHOT_PRE

  $vm_snapshot_post_hook = @(VM_SNAPSHOT_POST)
    mnt=/opt/backups/victoriametrics-snapshot
    state=/opt/backups/.victoriametrics-snapshot-name
    if mountpoint -q "$mnt"; then umount -R "$mnt"; fi
    rmdir "$mnt" 2>/dev/null
    if [ -s "$state" ]; then
      curl -fsS -m 60 -X POST "http://127.0.0.1:19090/snapshot/delete?snapshot=$(cat "$state")" > /dev/null \
        && rm -f "$state"
    fi
    | VM_SNAPSHOT_POST

  # Disaster recovery: the snapshot's data/ and metadata/ go into the volume
  # while VictoriaMetrics is stopped (VictoriaMetrics' documented way to
  # restore a snapshot); its cache is rebuilt on start.
  $vm_snapshot_restore_hook = @(VM_SNAPSHOT_RESTORE)
    set -eu
    docker volume create victoriametrics-data > /dev/null
    vol=$(docker volume inspect -f '{{.Mountpoint}}' victoriametrics-data)
    docker stop victoriametrics > /dev/null 2>&1 || true
    for d in data metadata; do
      mkdir -p "$vol/$d"
      rsync -a --delete "/opt/backups/victoriametrics-snapshot/$d/" "$vol/$d/"
    done
    rm -rf "$vol/cache" /opt/backups/victoriametrics-snapshot
    docker start victoriametrics > /dev/null 2>&1 || true
    | VM_SNAPSHOT_RESTORE

  $secobserve_pre_hook = @(SECOBSERVE_PRE)
    mkdir -p /opt/backups/secobserve-dumps && \
    docker exec secobserve-db sh -c 'pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"' \
      > /opt/backups/secobserve-dumps/secobserve.sql
    | SECOBSERVE_PRE

  $secobserve_restore_hook = @(SECOBSERVE_RESTORE)
    for i in $(seq 1 30); do
      docker exec secobserve-db pg_isready > /dev/null 2>&1 && break
      sleep 2
    done
    docker exec -i secobserve-db sh -c 'psql -U "$POSTGRES_USER" "$POSTGRES_DB"' \
      < /opt/backups/secobserve-dumps/secobserve.sql
    | SECOBSERVE_RESTORE

  $nocturne_pre_hook = @(NOCTURNE_PRE)
    mkdir -p /opt/backups/nocturne-dumps && \
    docker exec nocturne-postgres sh -c \
      'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -U "$POSTGRES_USER" "$POSTGRES_DB"' \
      > /opt/backups/nocturne-dumps/nocturne.sql
    | NOCTURNE_PRE

  $nocturne_restore_hook = @(NOCTURNE_RESTORE)
    for i in $(seq 1 30); do
      docker exec nocturne-postgres pg_isready > /dev/null 2>&1 && break
      sleep 2
    done
    docker exec -i nocturne-postgres sh -c \
      'PGPASSWORD="$POSTGRES_PASSWORD" psql -U "$POSTGRES_USER" "$POSTGRES_DB"' \
      < /opt/backups/nocturne-dumps/nocturne.sql
    | NOCTURNE_RESTORE

  # Cold copy of the controller (docs/ZITI_DR.md): stopped for ~2 s (on
  # purpose; the routers log "no controller available" meanwhile) so pki/
  # and raft/ are consistent, and with them the OpenTofu
  # state in tofu/ (scripts/ziti-tofu.sh; encrypted, the provider cache is
  # left out). `ziti fabric db snapshot` plus restore-from-db is not usable
  # (C2). Started again even if tar fails.
  # The routers need ~8 s to reconnect after the start (measured
  # 2026-12-22), and the plain copy goes to ugreen over Ziti right after
  # this hook: on 2026-12-17 and 12-22 that SFTP handshake failed ("ssh:
  # handshake failed: EOF") and the night had no on-prem copy. So wait (up to
  # 60 s) until ugreen's sshd answers through Ziti again. A TCP check would
  # not do: the local Ziti proxy accepts every connection itself.
  $ziti_wait_for_ugreen = "for i in \$(seq 1 30); do timeout 5 ssh-keyscan -T 5 -p ${ugreen_port} ${ugreen_host} 2>/dev/null | grep -q . && break; sleep 2; done"
  $ziti_controller_pre_hook_body = @(ZITI_PRE)
    install -d -m 700 /opt/backups/ziti-controller
    tofu=
    [ -d /opt/ziti-controller/tofu ] && tofu=tofu
    docker stop ziti-controller > /dev/null
    rc=0
    # shellcheck disable=SC2086  # $tofu is empty or one word
    ( umask 077; tar --exclude='events*.log' --exclude='tofu/.terraform' \
        -czf /opt/backups/ziti-controller/ziti-controller.tgz \
        -C /opt/ziti-controller/data pki raft -C /opt/ziti-controller $tofu ) || rc=$?
    docker start ziti-controller > /dev/null || rc=1
    | ZITI_PRE
  $ziti_controller_pre_hook = "${ziti_controller_pre_hook_body}${ziti_wait_for_ugreen}\nexit \$rc\n"

  $backup_service_configs = {
    'authelia' => {
      'paths'    => ['/opt/authelia'],
      'volumes'  => ['authelia_redis_data'],
      'critical' => true,
      'history_paths' => [{'label' => 'config', 'path' => '/opt/authelia'}],
    },
    'mailcow' => {
      'volumes'  => ['mailcowdockerized_vmail-vol-1', 'mailcowdockerized_mysql-vol-1'],
      'pre_hook' => $mailcow_pre_hook,
      'post_hook' => 'rm -rf /opt/backups/mailcow-dumps',
      'paths'    => ['/opt/backups/mailcow-dumps', '/opt/mailcow-dockerized/data'],
      'critical' => true,
      'history_paths' => [
        {'label' => 'database-dump', 'path' => '/opt/backups/mailcow-dumps'},
        {'label' => 'mailcow.conf', 'path' => '/opt/mailcow-dockerized/mailcow.conf'},
      ],
    },
    'kuma' => {
      'volumes'  => ['kuma_uptime-kuma-sqlite'],
      'critical' => false,
    },
    'ntfy' => {
      'volumes'  => ['ntfy_ntfy-data', 'ntfy_ntfy-cache'],
      'critical' => false,
    },
    'forgejo' => {
      'volumes'           => ['forgejo-data', 'forgejo-db-data'],
      'pre_hook'          => $forgejo_pre_hook,
      'paths'             => ['/opt/backups/forgejo-dumps'],
      'post_hook'         => 'rm -rf /opt/backups/forgejo-dumps',
      'restore_post_hook' => $forgejo_restore_hook,
      'recovery_skip_volumes' => ['forgejo-db-data'],
      'critical'          => true,
      'history_paths'     => [
        {'label' => 'database-dump', 'path' => '/opt/backups/forgejo-dumps'},
        {'label' => 'docker-compose.yml', 'path' => '/opt/forgejo/docker-compose.yml'},
        {'label' => '.env', 'path' => '/opt/forgejo/.env'},
      ],
    },
    'mail-archiver' => {
      'volumes'           => ['mail-archiver_mail-archiver-dp-keys'],
      'pre_hook'          => $mailarchiver_pre_hook,
      'paths'             => ['/opt/backups/mail-archiver-dumps'],
      'post_hook'         => 'rm -rf /opt/backups/mail-archiver-dumps',
      'restore_post_hook' => $mailarchiver_restore_hook,
      'critical'          => true,
      'history_paths'     => [
        {'label' => 'database-dump', 'path' => '/opt/backups/mail-archiver-dumps'},
        {'label' => 'service-config', 'path' => '/opt/mail-archiver'},
      ],
      'history_volumes'   => ['mail-archiver_mail-archiver-dp-keys'],
    },
    'umami' => {
      'volumes'           => ['umami_umami-db-data-v18'],
      'pre_hook'          => $umami_pre_hook,
      'paths'             => ['/opt/backups/umami-dumps'],
      'post_hook'         => 'rm -rf /opt/backups/umami-dumps',
      'restore_post_hook' => $umami_restore_hook,
      'recovery_skip_volumes' => ['umami_umami-db-data-v18'],
      'critical'          => false,
    },
    # victoriametrics-data as a snapshot (see $vm_snapshot_pre_hook), not a
    # live volume copy.
    'grafana' => {
      'volumes'           => ['grafana-data', 'loki-data'],
      'pre_hook'          => $vm_snapshot_pre_hook,
      'paths'             => ['/opt/backups/victoriametrics-snapshot'],
      'post_hook'         => $vm_snapshot_post_hook,
      'restore_post_hook' => $vm_snapshot_restore_hook,
      'critical'          => false,
    },
    'nocturne' => {
      'volumes'           => ['nocturne_nocturne-postgres-data'],
      'pre_hook'          => $nocturne_pre_hook,
      'paths'             => ['/opt/backups/nocturne-dumps'],
      'post_hook'         => 'rm -rf /opt/backups/nocturne-dumps',
      'restore_post_hook' => $nocturne_restore_hook,
      'recovery_skip_volumes' => ['nocturne_nocturne-postgres-data'],
      'critical'          => false,
    },
    # PocketBase: data.db and auxiliary.db (SQLite, WAL mode) in one volume,
    # backed up as a plain volume copy like kuma and authelia. glucava has no
    # export command and nuc has no sqlite3, so there is no consistent-snapshot
    # hook; a copy torn by a commit mid-copy is recovered by SQLite from the
    # WAL on first open. Stored credentials are encrypted with
    # vault_glucava_secret_key (nuc eyaml), which this backup does not contain.
    # strava-gateway-data: the gateway's synced activities, password and
    # encrypted Strava cookies. It could be rebuilt, at the price of a new
    # sign-in and days of backfill.
    'glucava' => {
      'volumes'         => ['glucava-data', 'strava-gateway-data'],
      'critical'        => true,
      'history_volumes' => ['glucava-data'],
    },
    # Logical pg_dump like umami/nocturne; the postgres volume itself is skipped
    # on recovery (the dump is imported after the DB starts).
    'sure' => {
      'volumes'           => ['sure-app-storage', 'sure-postgres-data'],
      'pre_hook'          => $sure_pre_hook,
      'paths'             => ['/opt/backups/sure-dumps'],
      'post_hook'         => 'rm -rf /opt/backups/sure-dumps',
      'restore_post_hook' => $sure_restore_hook,
      'recovery_skip_volumes' => ['sure-postgres-data'],
      'critical'          => true,
      'history_paths'     => [
        {'label' => 'database-dump', 'path' => '/opt/backups/sure-dumps'},
        {'label' => 'service-config', 'path' => '/opt/sure'},
      ],
      'history_volumes'   => ['sure-app-storage'],
    },
    # Logical pg_dump like sure; the postgres volume itself is skipped on
    # recovery.
    'secobserve' => {
      'volumes'           => ['secobserve-postgres-data'],
      'pre_hook'          => $secobserve_pre_hook,
      'paths'             => ['/opt/backups/secobserve-dumps'],
      'post_hook'         => 'rm -rf /opt/backups/secobserve-dumps',
      'restore_post_hook' => $secobserve_restore_hook,
      'recovery_skip_volumes' => ['secobserve-postgres-data'],
      'critical'          => true,
      'history_paths'     => [
        {'label' => 'database-dump', 'path' => '/opt/backups/secobserve-dumps'},
        {'label' => 'service-config', 'path' => '/opt/secobserve'},
      ],
    },
    'newsletter' => {
      'volumes'  => ['newsletter_newsletter-data'],
      'critical' => true,
      'history_paths' => [{'label' => 'service-config', 'path' => '/opt/newsletter'}],
      'history_volumes' => ['newsletter_newsletter-data'],
    },
    'crowdsec' => {
      'volumes'  => ['crowdsec-config', 'crowdsec-data', 'crowdsec-web-ui-data'],
      'critical' => false,
    },
    # Found missing during the ansible/-vs-openvox parity audit
    # (2026-09-02) - every comparable service already had backup coverage,
    # this one didn't, so a host rebuild would silently lose every
    # deployed canary token with no warning. redis-data holds token
    # definitions/trigger history; canarytokens-uploads holds any
    # file-based canaries (Word docs etc).
    'canarytokens' => {
      'volumes'  => ['canarytokens_redis-data', 'canarytokens_canarytokens-uploads'],
      'critical' => false,
    },
    'ziti-controller' => {
      'volumes'         => [],
      'pre_hook'        => $ziti_controller_pre_hook,
      'sensitive_paths' => ['/opt/backups/ziti-controller'],
      'post_hook'       => 'rm -rf /opt/backups/ziti-controller',
      'critical'        => true,
    },
  }

  $host_configs = $backup_service_configs.filter |$k, $v| { $k in $services }
  # Explicit fresh-host recovery only. Database volumes are skipped where a
  # logical dump is available; the existing post-deploy hook imports it after
  # PostgreSQL starts, avoiding an unsafe double-restore.
  $requested_recovery = $facts['openvox_recovery_services'] ? {
    undef => [],
    ''    => [],
    default => split($facts['openvox_recovery_services'], ','),
  }
  $unknown_recovery = $requested_recovery.filter |$name| { !($name in $services) }
  if !empty($unknown_recovery) {
    fail("Unknown or non-local-backup recovery selection: ${unknown_recovery.join(', ')}")
  }
  $recovery_services = $requested_recovery
  # Where recovery reads from: pCloud unless the run asks for ugreen
  # (make openvox-recovery FROM=ugreen), e.g. when pCloud is unreachable.
  $recovery_from = $facts['openvox_recovery_from'] ? {
    undef    => 'pcloud',
    ''       => 'pcloud',
    'pcloud' => 'pcloud',
    'ugreen' => 'ugreen',
    default  => fail("Unknown recovery source: ${facts['openvox_recovery_from']} (pcloud or ugreen)"),
  }

  # backup.sh / restore.sh are rendered from real EPP templates
  # (templates/backup/{backup,restore}.sh.epp) instead of the
  # Puppet-`+`-is-arithmetic-only workaround this role used to need
  # (`[...].join('')` chains built up by hand) - EPP's own control-flow
  # tags (`<% %>`/`<%= %>`) replace what used to be `.reduce`/`.map`/
  # `.join('')` gymnastics over $host_configs, and don't collide with
  # bash's own `$VAR`/`${VAR}` syntax the way naive string interpolation
  # would, so no quoting workaround is needed there either.
  $backup_sh_content = epp('roles/backup/backup.sh.epp', {
    'host_configs'    => $host_configs,
    'remote_name'     => $remote_name,
    'remote_path'     => $remote_path,
    'local_path'      => $local_path,
    'hostname'        => $hostname,
    'retention_days'  => $retention_days,
    'item_timeout'    => $item_timeout,
    'transfers'       => $transfers,
    'checkers'        => $checkers,
    'bwlimit'         => $bwlimit,
    'history_enabled' => $history_enabled,
    'history_remote_path' => $history_remote_path,
    'history_daily'   => $history_daily,
    'history_weekly'  => $history_weekly,
    'history_monthly' => $history_monthly,
    'ntfy_url'        => $ntfy_url,
    'age_recipient'   => $sensitive_age_recipient,
  })

  # backup.sh and verify.sh publish as the ntfy user backup.
  ensure_resource('roles::ntfy_token_file', 'backup', {})

  $restore_sh_content = epp('roles/backup/restore.sh.epp', {
    'host_configs' => $host_configs,
    'remote_name'  => $remote_name,
    'remote_path'  => $remote_path,
    'local_path'   => $local_path,
    'hostname'     => $hostname,
  })

  $verify_sh_content = epp('roles/backup/verify.sh.epp', {
    'remote_name' => $remote_name,
    'remote_path' => $remote_path,
    'local_path'  => $local_path,
    'hostname'    => $hostname,
    'ntfy_url'    => $verification_ntfy_url,
    'host_configs' => $host_configs,
    'restore_postgres' => $verification_restore_postgres.filter |$svc, $cfg| { $svc in $host_configs },
    'restore_mariadb'  => $verification_restore_mariadb.filter |$svc, $cfg| { $svc in $host_configs },
    'restore_sqlite'   => $verification_restore_sqlite_volumes.filter |$vol| {
      $host_configs.any |$svc, $cfg| { $vol in $cfg['volumes'] }
    },
    'restore_max_mib'  => $verification_restore_max_mib,
    'dump_max_age_h'   => $verification_dump_max_age_hours,
  })

  # ==========================================================================
  # Filesystem layout, rclone, generated scripts, systemd timer
  # ==========================================================================
  package { 'rclone':
    ensure => installed,
  }

  if $host_configs.any |$name, $cfg| { $cfg['sensitive_paths'] } {
    if $sensitive_age_recipient !~ /^age1[0-9a-z]{58}$/ {
      fail('roles::backup::sensitive_age_recipient must be an age public key (age1...) for services with sensitive_paths')
    }
    # EPEL on the EL hosts.
    package { 'age':
      ensure => installed,
    }
  }

  # /root/.config does not exist on a fresh install (puppet file does not
  # create parents).
  file { dirname($rclone_config_path):
    ensure => directory,
    mode   => '0700',
  }

  if $local_path_bind_source {
    # The unit name is the escaped mount point (opt-backups.mount for
    # /opt/backups). Mounted before anything is written below $local_path,
    # so nothing lands on the root disk underneath it.
    $mount_unit = "${regsubst($local_path.regsubst('^/', ''), '/', '-', 'G')}.mount"
    file { $local_path_bind_source:
      ensure => directory,
      mode   => '0700',
    }
    file { "/etc/systemd/system/${mount_unit}":
      ensure  => file,
      mode    => '0644',
      content => "# Managed by OpenVox (roles::backup::local_path_bind_source).\n[Unit]\nDescription=Backup staging ${local_path} on ${local_path_bind_source}\nRequiresMountsFor=${local_path_bind_source}\n\n[Mount]\nWhat=${local_path_bind_source}\nWhere=${local_path}\nType=none\nOptions=bind\n\n[Install]\nWantedBy=local-fs.target\n",
    }
    exec { 'backup-staging-mount-reload':
      command     => '/usr/bin/systemctl daemon-reload',
      refreshonly => true,
      subscribe   => File["/etc/systemd/system/${mount_unit}"],
    }
    service { $mount_unit:
      ensure  => running,
      enable  => true,
      require => [Exec['backup-staging-mount-reload'], File[$local_path_bind_source]],
      before  => File[$local_path],
    }
  }

  file { [$local_path, "${local_path}/volumes", "${local_path}/scripts", "${local_path}/logs", "${local_path}/verification", $rclone_config_path]:
    ensure => directory,
    mode   => '0700',
  }

  $wd_cloud_block = $wd_cloud_password.unwrap ? {
    ''      => '',
    default => "\n[wd-cloud]\ntype = smb\nhost = 192.168.50.176\nuser = ${wd_cloud_user.unwrap}\npass = ${wd_cloud_password.unwrap}\n",
  }

  $ugreen_known_hosts = "${rclone_config_path}/ugreen_known_hosts"
  $ugreen_pin = $ugreen_host ? {
    # host_key_algorithms: Go's SSH client prefers ECDSA, sshd then shows
    # its ECDSA key and rclone reports a mismatch against the pinned
    # ed25519 one ("knownhosts: key mismatch", 2026-11-09).
    '127.0.0.1' => "port = ${ugreen_port}\nknown_hosts_file = ${ugreen_known_hosts}\nhost_key_algorithms = ssh-ed25519\n",
    default     => '',
  }
  if $ugreen_host == '127.0.0.1' {
    if $ugreen_hostkey == '' {
      fail('roles::backup: ugreen_host 127.0.0.1 needs ugreen_hostkey (backup_sftp_ugreen_hostkey) to pin')
    }
    file { $ugreen_known_hosts:
      ensure  => file,
      mode    => '0644',
      content => "[127.0.0.1]:${ugreen_port} ${ugreen_hostkey}\n",
      require => File[$rclone_config_path],
    }
  }

  $rclone_conf_content = Sensitive(
    "# rclone configuration for pCloud\n# Managed by OpenVox - do not edit manually\n\n[${remote_name}]\ntype = pcloud\nhostname = eapi.pcloud.com\ntoken = ${pcloud_token.unwrap}\n\n[ugreen]\ntype = sftp\nhost = ${ugreen_host}\n${ugreen_pin}user = rclone-backup\nkey_file = /opt/backup-remote/ssh/id_ed25519\nshell_type = unix\nmd5sum_command = none\nsha1sum_command = none\n${wd_cloud_block}"
  )

  # The ugreen leg's key. Generated on nuc (roles::backup_remote_key); any
  # other backup host gets the same private key from its own eyaml
  # (vault_backup_remote_ssh_key), so a rebuild restores it. mljr ran
  # without it from its EL10 rebuild (2026-10-25) to 2026-11-07, because it
  # had only ever been copied by hand.
  $backup_remote_ssh_key = Sensitive(lookup('vault_backup_remote_ssh_key', { 'default_value' => '' }))
  if $backup_remote_ssh_key.unwrap != '' {
    file { ['/opt/backup-remote', '/opt/backup-remote/ssh']:
      ensure => directory,
      owner  => 'root',
      group  => 'root',
      mode   => '0700',
    }
    file { '/opt/backup-remote/ssh/id_ed25519':
      ensure    => file,
      owner     => 'root',
      group     => 'root',
      mode      => '0600',
      content   => Sensitive("${backup_remote_ssh_key.unwrap}\n"),
      show_diff => false,
    }
  }

  file { "${rclone_config_path}/rclone.conf":
    ensure    => file,
    mode      => '0600',
    content   => $rclone_conf_content,
    show_diff => false,
    require   => File[$rclone_config_path],
  }

  file { "${local_path}/scripts/backup.sh":
    ensure  => file,
    mode    => '0700',
    content => $backup_sh_content,
    require => File["${local_path}/scripts"],
  }

  file { "${local_path}/scripts/restore.sh":
    ensure  => file,
    mode    => '0700',
    content => $restore_sh_content,
    require => File["${local_path}/scripts"],
  }

  if !empty($recovery_services) {
    exec { 'backup-recovery-fresh-host-guard':
      command => "test ! -e ${base_path}/.homelab-initialized",
      path    => ['/usr/bin', '/bin'],
      require => [File["${local_path}/scripts/restore.sh"], File["${rclone_config_path}/rclone.conf"]],
    }
    $recovery_services.each |$service| {
      $skip_volumes = pick($host_configs[$service]['recovery_skip_volumes'], []).join(',')
      $skip_arg = $skip_volumes ? { '' => '', default => " --skip-volumes ${skip_volumes}" }
      exec { "backup-recovery-${service}":
        command => "${local_path}/scripts/restore.sh --force --from ${recovery_from}${skip_arg} --service ${service}",
        timeout => 21600,
        path    => ['/usr/local/bin', '/usr/bin', '/bin'],
        require => Exec['backup-recovery-fresh-host-guard'],
      }
    }
  }

  file { "${local_path}/scripts/verify.sh":
    ensure  => file,
    mode    => '0700',
    content => $verify_sh_content,
    require => File["${local_path}/scripts"],
  }

  file { '/etc/systemd/system/homelab-backup-verify@.service':
    ensure  => file,
    mode    => '0644',
    content => "[Unit]\nDescription=Homelab backup verification (%i)\nAfter=network-online.target\nWants=network-online.target\n\n[Service]\nType=oneshot\nExecStart=${local_path}/scripts/verify.sh %i\nTimeoutStartSec=21600\nNice=19\nIOSchedulingClass=idle\n",
    notify  => Exec['backup-systemd-reload'],
  }

  file { '/etc/systemd/system/homelab-backup-verify-integrity.timer':
    ensure  => file,
    mode    => '0644',
    content => "[Unit]\nDescription=Weekly homelab backup integrity verification\n\n[Timer]\nOnCalendar=${verification_integrity_schedule}\nPersistent=true\nRandomizedDelaySec=15min\nUnit=homelab-backup-verify@integrity.service\n\n[Install]\nWantedBy=timers.target\n",
    notify  => Exec['backup-systemd-reload'],
  }

  file { '/etc/systemd/system/homelab-backup-verify-restore.timer':
    ensure  => file,
    mode    => '0644',
    content => "[Unit]\nDescription=Monthly homelab backup disposable restore verification\n\n[Timer]\nOnCalendar=${verification_restore_schedule}\nPersistent=true\nRandomizedDelaySec=15min\nUnit=homelab-backup-verify@restore.service\n\n[Install]\nWantedBy=timers.target\n",
    notify  => Exec['backup-systemd-reload'],
  }

  $cpu_quota_line = $cpu_quota ? {
    ''      => '',
    default => ['CPUQuota=', $cpu_quota, "\n"].join(''),
  }

  file { '/etc/systemd/system/homelab-backup.service':
    ensure  => file,
    mode    => '0644',
    content => ["[Unit]\nDescription=Homelab Backup Service\nAfter=network-online.target docker.service\nWants=network-online.target\n\n[Service]\nType=oneshot\nExecStart=${local_path}/scripts/backup.sh\nStandardOutput=journal\nStandardError=journal\nTimeoutStartSec=10800\nNice=19\nIOSchedulingClass=idle\n", $cpu_quota_line, "\n[Install]\nWantedBy=multi-user.target\n"].join(''),
    notify  => Exec['backup-systemd-reload'],
  }

  file { '/etc/systemd/system/homelab-backup.timer':
    ensure  => file,
    mode    => '0644',
    content => "[Unit]\nDescription=Homelab Backup Timer\n\n[Timer]\nOnCalendar=${backup_schedule}\nPersistent=true\nRandomizedDelaySec=15min\nUnit=homelab-backup.service\n\n[Install]\nWantedBy=timers.target\n",
    notify  => Exec['backup-systemd-reload'],
  }

  exec { 'backup-systemd-reload':
    command     => '/usr/bin/systemctl daemon-reload',
    refreshonly => true,
  }

  service { 'homelab-backup.timer':
    ensure  => running,
    enable  => true,
    require => [File['/etc/systemd/system/homelab-backup.timer'], Exec['backup-systemd-reload']],
  }

  service { ['homelab-backup-verify-integrity.timer', 'homelab-backup-verify-restore.timer']:
    ensure  => running,
    enable  => true,
    require => [
      File['/etc/systemd/system/homelab-backup-verify-integrity.timer'],
      File['/etc/systemd/system/homelab-backup-verify-restore.timer'],
      Exec['backup-systemd-reload'],
    ],
  }

  # Fresh-install marker. `replace => false` deliberately: unlike the
  # Ansible task (which has no such guard and re-writes this file, with a
  # fresh embedded timestamp, on every single run), this only ever
  # creates it once. Functionally equivalent - the file's mere existence
  # is the only thing anything reads - and it stops a spurious diff every
  # apply on hosts that are already initialized (both real targets today).
  file { "${base_path}/.homelab-initialized":
    ensure  => file,
    mode    => '0644',
    replace => false,
    content => "# Homelab Initialization Flag\n# Host: ${hostname}\n#\n# This file indicates that the host has been initialized.\n# Delete this file to allow a manual restore workflow (see restore.sh).\n",
    require => $recovery_services.empty ? {
      true    => undef,
      default => $recovery_services.map |$service| { Exec["backup-recovery-${service}"] },
    },
  }
}
