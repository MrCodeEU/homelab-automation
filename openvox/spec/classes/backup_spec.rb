require 'spec_helper'

describe 'roles::backup' do
  let(:params) do
    {
      services: ['forgejo', 'umami'],
      hostname: 'spec-host',
      ugreen_hostkey: 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKey',
    }
  end

  it { is_expected.to compile.with_all_deps }

  it do
    is_expected.to contain_file('/opt/backups/scripts/backup.sh').with(
      ensure: 'file',
      mode: '0700',
      require: 'File[/opt/backups/scripts]',
    )
  end

  it 'renders only this host\'s selected service backup contract' do
    is_expected.to contain_file('/opt/backups/scripts/backup.sh').with(
      content: %r{Processing service: forgejo},
    )
    is_expected.to contain_file('/opt/backups/scripts/backup.sh').with(
      content: %r{backup_volume "forgejo-db-data"},
    )
    is_expected.to contain_file('/opt/backups/scripts/backup.sh').with(
      content: %r{Processing service: umami},
    )
    is_expected.to contain_file('/opt/backups/scripts/backup.sh').with(
      content: %r{backup_volume "umami_umami-db-data-v18"},
    )
  end

  it 'caps the wd-cloud leg, which crosses the Wi-Fi mesh' do
    is_expected.to contain_file('/opt/backups/scripts/backup.sh').with(
      content: %r{WD_CLOUD_BWLIMIT="9M"\n.*rclone sync "\$snapshot_dir" "\$\{WD_CLOUD_REMOTE\}backup/\$\{remote_suffix\}" \\\n\s+--transfers 2 --checkers 4 --bwlimit "\$WD_CLOUD_BWLIMIT"}m,
    )
  end

  context 'with the staging on another disk' do
    let(:params) { super().merge(local_path_bind_source: '/srv/container-runtime/backups') }

    it 'bind-mounts it at /opt/backups before anything is written there' do
      unit = catalogue.resource('file', '/etc/systemd/system/opt-backups.mount')[:content]
      expect(unit).to include("What=/srv/container-runtime/backups\nWhere=/opt/backups\nType=none\nOptions=bind\n")
      is_expected.to contain_service('opt-backups.mount').with(ensure: 'running', enable: true)
        .that_comes_before('File[/opt/backups]')
    end
  end

  it 'mounts nothing by default' do
    is_expected.not_to contain_file('/etc/systemd/system/opt-backups.mount')
  end

  context 'with the Ziti controller' do
    let(:params) { super().merge(services: ['ziti-controller'], sensitive_age_recipient: 'age1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq') }
    let(:backup) { catalogue.resource('file', '/opt/backups/scripts/backup.sh')[:content] }

    it 'waits for ugreen through Ziti after restarting the controller, then keeps the tar status' do
      start = backup.index('docker start ziti-controller')
      wait = backup.index('ssh-keyscan -T 5 -p 2422 127.0.0.1')
      expect(wait).to be > start
      expect(backup.index('exit $rc', wait)).to be > wait
    end
  end

  context 'with grafana' do
    let(:params) { super().merge(services: ['grafana']) }
    let(:backup) { catalogue.resource('file', '/opt/backups/scripts/backup.sh')[:content] }

    it 'backs up a VictoriaMetrics snapshot, never the live volume' do
      expect(backup).to include('backup_path "/opt/backups/victoriametrics-snapshot"')
      expect(backup).not_to include('backup_volume "victoriametrics-data"')
      expect(backup).to include('/snapshot/create', 'mount -o bind,ro', 'umount -R', '/snapshot/delete')
    end

    it 'unmounts and deletes the snapshot after the paths, so they never sync an empty directory' do
      path_at = backup.index('backup_path "/opt/backups/victoriametrics-snapshot"')
      expect(backup.index('run_post_hook "grafana"')).to be > path_at
    end
  end

  it do
    is_expected.to contain_file('/opt/backups/scripts/restore.sh').with(
      ensure: 'file',
      mode: '0700',
      content: %r{forgejo\)},
    )
  end

  # rclone.conf is Sensitive; with_content cannot match through that.
  def rclone_conf
    content = catalogue.resource('File', '/root/.config/rclone/rclone.conf')[:content]
    content.respond_to?(:unwrap) ? content.unwrap : content
  end

  it 'reaches ugreen over the Ziti proxy by default and pins the host key' do
    expect(rclone_conf).to match(
      %r{\[ugreen\]\ntype = sftp\nhost = 127\.0\.0\.1\nport = 2422\nknown_hosts_file = /root/\.config/rclone/ugreen_known_hosts\nhost_key_algorithms = ssh-ed25519\nuser = rclone-backup\n},
    )
    is_expected.to contain_file('/root/.config/rclone/ugreen_known_hosts').with_content(
      "[127.0.0.1]:2422 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKey\n",
    )
  end

  context 'with ugreen over the Ziti proxy but no host key' do
    let(:params) { super().merge(ugreen_hostkey: '') }

    it { is_expected.to compile.and_raise_error(%r{needs ugreen_hostkey}) }
  end

  it 'keeps the rclone configuration owner-only and out of reports' do
    is_expected.to contain_file('/root/.config/rclone/rclone.conf').with(
      ensure: 'file',
      mode: '0600',
      show_diff: false,
    )
  end

  it do
    is_expected.to contain_file('/etc/systemd/system/homelab-backup.timer').with(
      ensure: 'file',
      mode: '0644',
      content: %r{OnCalendar=\*-\*-\* 03:00:00},
      notify: 'Exec[backup-systemd-reload]',
    )
  end

  it do
    is_expected.to contain_service('homelab-backup.timer').with(
      ensure: 'running',
      enable: true,
      require: [
        'File[/etc/systemd/system/homelab-backup.timer]',
        'Exec[backup-systemd-reload]',
      ],
    )
  end

  {
    'homelab-backup-verify-integrity.timer' => 'Sun *-*-* 04:30:00',
    'homelab-backup-verify-restore.timer' => 'Sun *-*-01..07 08:30:00',
  }.each do |timer, schedule|
    it do
      is_expected.to contain_file("/etc/systemd/system/#{timer}").with(
        ensure: 'file',
        mode: '0644',
        content: %r{OnCalendar=#{Regexp.escape(schedule)}},
        notify: 'Exec[backup-systemd-reload]',
      )
      is_expected.to contain_service(timer).with(
        ensure: 'running',
        enable: true,
      )
    end
  end

  context 'restore verification' do
    let(:verify) { catalogue.resource('file', '/opt/backups/scripts/verify.sh')[:content] }

    it 'restores dumps only for services in this host\'s contract' do
      expect(verify).to match(%r{^  restore_postgres 'forgejo' 'forgejo-dumps/forgejo\.sql' 'postgres:18\.6-alpine'$})
      expect(verify).to match(%r{^  restore_postgres 'umami' 'umami-dumps/umami\.sql'})
      expect(verify).not_to match(%r{restore_postgres 'sure'})
      expect(verify).not_to match(%r{restore_postgres 'secobserve'})
    end

    it 'checks only SQLite volumes that are in the contract' do
      # neither kuma nor glucava is selected here
      expect(verify).not_to match(%r{^  restore_sqlite })
    end

    it 'runs the throwaway restore without network and cleans up' do
      expect(verify).to match(%r{--network none})
      expect(verify).to match(%r{docker volume rm -f "\$PG_VOLUME"})
      expect(verify).to match(%r{DUMP_MAX_AGE_S=\$\(\( 72 \* 3600 \)\)})
    end

    context 'with mailcow selected' do
      let(:params) { super().merge(services: ['mailcow']) }

      it do
        expect(verify).to match(%r{^  restore_mariadb 'mailcow' 'mailcow-dumps/mailcow\.sql' 'mariadb:10\.11' 'mailcow' 'mailcow-dumps/mailcow\.conf mailcow-dumps/redis-dump\.rdb'$})
      end
    end

    it 'does not restore mariadb for hosts without mailcow' do
      expect(verify).not_to match(%r{^  restore_mariadb })
    end

    context 'with kuma and glucava selected' do
      let(:params) { super().merge(services: ['kuma', 'glucava']) }

      it do
        expect(verify).to match(%r{^  restore_sqlite 'kuma_uptime-kuma-sqlite'$})
        expect(verify).to match(%r{^  restore_sqlite 'glucava-data'$})
      end
    end
  end

  context 'with the ziti controller (sensitive paths)' do
    let(:recipient) { 'age1' + ('q' * 58) }
    let(:params) { super().merge(services: ['ziti-controller'], sensitive_age_recipient: recipient) }
    let(:backup) { catalogue.resource('File', '/opt/backups/scripts/backup.sh')[:content] }

    it { is_expected.to compile.with_all_deps }
    it { is_expected.to contain_package('age') }

    it 'sends the plain copy to ugreen only and an encrypted one to pCloud' do
      expect(backup).to match(%r{^AGE_RECIPIENT="#{recipient}"$})
      expect(backup).to match(%r{^    backup_sensitive_path "ziti-controller" "/opt/backups/ziti-controller" \|\| service_failed=true$})
      expect(backup).not_to match(%r{backup_path "/opt/backups/ziti-controller"})
      expect(backup).to match(%r{sync_to_ugreen "\$source_path" "sensitive/\$\{backup_name\}"})
      expect(backup).to match(%r{\| age -r "\$AGE_RECIPIENT" -o "\$encrypted"})
    end

    it 'takes a cold copy and always starts the controller again' do
      expect(backup).to match(%r{docker stop ziti-controller})
      expect(backup).to match(%r{docker start ziti-controller > /dev/null \|\| rc=1})
      expect(backup).to match(%r{rm -rf /opt/backups/ziti-controller})
    end

    context 'without an age recipient' do
      let(:params) { super().merge(sensitive_age_recipient: '') }

      it { is_expected.to compile.and_raise_error(%r{sensitive_age_recipient must be an age public key}) }
    end
  end

  it { is_expected.not_to contain_package('age') }
  it { is_expected.not_to contain_file('/opt/backup-remote/ssh/id_ed25519') }

  context 'with the ugreen key in eyaml' do
    let(:hiera_config) { File.expand_path('../fixtures/backup_hiera.yaml', __dir__) }

    it do
      is_expected.to contain_file('/opt/backup-remote/ssh/id_ed25519').with(
        mode: '0600', owner: 'root', show_diff: false,
      )
    end
    it { is_expected.to contain_file('/opt/backup-remote/ssh').with(mode: '0700') }
  end

  it 'alerts when the ugreen key is missing instead of skipping silently' do
    expect(catalogue.resource('File', '/opt/backups/scripts/backup.sh')[:content])
      .to match(%r{send_notification "ugreen key missing on spec-host: .*" "high"})
  end

  context 'when backup CPU quota is configured' do
    let(:params) do
      super().merge(cpu_quota: '35%')
    end

    it do
      is_expected.to contain_file('/etc/systemd/system/homelab-backup.service').with(
        content: %r{CPUQuota=35%},
      )
    end
  end

  context 'when fresh-host recovery selects a dump-backed service' do
    let(:facts) { { openvox_recovery_services: 'forgejo' } }

    it do
      is_expected.to contain_exec('backup-recovery-forgejo').with(
        command: %r{/opt/backups/scripts/restore\.sh --force --from pcloud --skip-volumes forgejo-db-data --service forgejo},
        require: 'Exec[backup-recovery-fresh-host-guard]',
      )
    end
  end

  context 'when fresh-host recovery selects Umami' do
    let(:facts) { { openvox_recovery_services: 'umami' } }

    it do
      is_expected.to contain_exec('backup-recovery-umami').with(
        command: %r{/opt/backups/scripts/restore\.sh --force --from pcloud --skip-volumes umami_umami-db-data-v18 --service umami},
        require: 'Exec[backup-recovery-fresh-host-guard]',
      )
    end
  end

  context 'when fresh-host recovery reads from ugreen' do
    let(:facts) { { openvox_recovery_services: 'forgejo', openvox_recovery_from: 'ugreen' } }

    it do
      is_expected.to contain_exec('backup-recovery-forgejo').with(
        command: %r{/opt/backups/scripts/restore\.sh --force --from ugreen --skip-volumes forgejo-db-data --service forgejo},
      )
    end
  end

  context 'when recovery names an unknown source' do
    let(:facts) { { openvox_recovery_services: 'forgejo', openvox_recovery_from: 'wd' } }

    it { is_expected.to compile.and_raise_error(%r{Unknown recovery source: wd}) }
  end

  context 'when recovery selects a service not backed up by this host' do
    let(:facts) { { openvox_recovery_services: 'not-local' } }

    it { is_expected.to compile.and_raise_error(%r{Unknown or non-local-backup recovery selection}) }
  end
end
