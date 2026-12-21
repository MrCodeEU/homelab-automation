require 'spec_helper'

describe 'roles::base' do
  it { is_expected.to compile.with_all_deps }

  it 'keeps optional host changes disabled by default' do
    is_expected.not_to contain_exec('base-swap')
    is_expected.not_to contain_roles__firewalld__port('ssh-breakglass')
    is_expected.not_to contain_package('cloud-init')
    is_expected.not_to contain_file('/etc/systemd/system/cockpit.socket.d/override.conf')
    is_expected.not_to contain_exec('base-docker-prune')
    is_expected.not_to contain_exec('base-reboot-if-needed')
    is_expected.not_to contain_reboot('base-reboot-after-run')
  end

  it 'uses read-only guards for stateful base scripts' do
    {
      'base-timezone' => 'timezone-check.sh',
      'base-dnf-conf' => 'dnf-conf-check.sh',
      'base-fail2ban-remove' => 'fail2ban-remove-check.sh',
    }.each do |title, check_script|
      is_expected.to contain_exec(title).with(
        unless: %r{#{Regexp.escape(check_script)}},
      )
    end
  end

  it 'persists journald data and restarts only after its configuration changes' do
    is_expected.to contain_file('/var/log/journal').with(
      ensure: 'directory',
      owner: 'root',
      group: 'systemd-journal',
      mode: '2755',
    )
    is_expected.to contain_file('/etc/systemd/journald.conf.d/99-persistent.conf').with(
      notify: 'Exec[base-journald-restart]',
      content: %r{Storage=persistent},
    )
    is_expected.to contain_exec('base-journald-restart').with(
      refreshonly: true,
      require: 'File[/var/log/journal]',
    )
  end

  it 'limits the trusted firewall zone to the declared sources' do
    is_expected.to contain_roles__firewalld__zone_sources('trusted').with(
      zone: 'trusted',
      sources: [],
    )
  end

  context 'with a public rich rule' do
    let(:params) do
      { public_rich_rules: { 'ollama-lan-homeassistant' => 'rule family="ipv4" source address="192.168.50.31/32" port port="11434" protocol="tcp" accept' } }
    end

    it 'adds it to the public zone, runtime and permanent' do
      is_expected.to contain_roles__firewalld__rich_rule('ollama-lan-homeassistant').with(zone: 'public')
      is_expected.to contain_exec('firewalld-rich-rule-ollama-lan-homeassistant')
        .with_command(%r{--zone=public --add-rich-rule=.*192\.168\.50\.31/32.* && firewall-cmd --permanent --zone=public --add-rich-rule=})
        .with_unless(%r{--query-rich-rule=})
    end
  end

  context 'during weekly maintenance' do
    let(:facts) { { openvox_weekly_maintenance: 'true' } }

    it 'enables only the explicitly scheduled prune and reboot actions' do
      is_expected.to contain_exec('base-docker-prune').with(
        timeout: 600,
        require: 'Service[docker]',
      )
      is_expected.to contain_exec('base-reboot-if-needed').with(
        unless: %r{reboot-needed-check\.sh},
        notify: 'Reboot[base-reboot-after-run]',
      )
      is_expected.to contain_reboot('base-reboot-after-run').with(
        apply: 'finished',
      )
    end
  end

  context 'with the opt-in SSH break-glass path' do
    let(:params) do
      {
        public_ip: '203.0.113.10',
        ssh_breakglass_port: 2222,
      }
    end

    it 'opens only the configured TCP port and orders SSH after SELinux' do
      is_expected.to contain_roles__firewalld__port('ssh-breakglass').with(
        ensure: 'present',
        zone: 'public',
        port: 2222,
        protocol: 'tcp',
      )
      is_expected.to contain_exec('base-selinux-breakglass-port').with(
        unless: %r{selinux-breakglass-port-check\.sh},
      )
      is_expected.to contain_exec('base-ssh-breakglass').with(
        unless: %r{ssh-breakglass-check\.sh},
        require: 'Exec[base-selinux-breakglass-port]',
      )
    end

    it 'removes cloud-init and dhcpcd (Facter scanned /proc for dhcpcd on every run and sometimes crashed)' do
      is_expected.to contain_package('cloud-init').with_ensure('absent')
      is_expected.to contain_package('dhcpcd').with(
        ensure: 'absent',
        require: 'Package[cloud-init]',
      )
    end
  end

  context 'with Cockpit disabled' do
    let(:params) { { cockpit_disabled: true } }

    it 'stops the socket and closes the firewall service' do
      is_expected.to contain_service('cockpit.socket').with(ensure: 'stopped', enable: false)
      is_expected.to contain_roles__firewalld__service('cockpit-public').with(ensure: 'absent', zone: 'public', service: 'cockpit')
      is_expected.not_to contain_file('/etc/systemd/system/cockpit.socket.d/override.conf')
    end
  end

  context 'with both Cockpit switches on' do
    let(:params) { { cockpit_disabled: true, cockpit_console_enabled: true } }

    it { is_expected.to compile.and_raise_error(%r{exclusive}) }
  end

  context 'with the opt-in Cockpit console' do
    let(:params) { { cockpit_console_enabled: true } }

    it 'binds Cockpit to loopback and removes its public firewall service' do
      is_expected.to contain_file('/etc/systemd/system/cockpit.socket.d/override.conf').with(
        content: "[Socket]\nListenStream=\nListenStream=127.0.0.1:9090\n",
        notify: 'Exec[base-cockpit-reload]',
      )
      is_expected.to contain_roles__firewalld__service('cockpit-public').with(
        ensure: 'absent',
        zone: 'public',
        service: 'cockpit',
      )
      is_expected.to contain_exec('base-cockpit-reload').with(
        refreshonly: true,
      )
    end
  end
end
