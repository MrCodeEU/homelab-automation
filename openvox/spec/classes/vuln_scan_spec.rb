require 'json'
require 'spec_helper'

describe 'roles::vuln_scan' do
  let(:hiera_config) { File.expand_path('../fixtures/vuln_scan_hiera.yaml', __dir__) }
  let(:params) { { dojo_url: 'http://127.0.0.1:8101' } }

  it { is_expected.to compile.with_all_deps }

  it 'does not enrich findings unless asked to (only the DefectDojo host should)' do
    is_expected.not_to contain_file('/etc/systemd/system/dd-enrich.timer')
    is_expected.not_to contain_service('dd-enrich.timer')
  end

  it 'schedules Nuclei around the Sunday maintenance windows and the 03:00 Nextcloud backup' do
    timer = catalogue.resource('file', '/etc/systemd/system/nuclei-scan.timer')
    expect(timer[:content]).to include(
      "OnCalendar=Mon..Sat *-*-* 00:30:00\nOnCalendar=Sat *-*-* 22:30:00\nPersistent=true",
    )
  end

  it 'quotes the DefectDojo product so systemd does not split it at a space' do
    unit = catalogue.resource('file', '/etc/systemd/system/nuclei-scan.service')
    expect(unit[:content]).to include(%(Environment="DOJO_PRODUCT=public"\n))
  end

  context 'with a product name that contains a space' do
    let(:params) { super().merge(nuclei_product: 'public hostnames') }

    it 'keeps the whole name in one assignment' do
      unit = catalogue.resource('file', '/etc/systemd/system/nuclei-scan.service')
      expect(unit[:content]).to include(%(Environment="DOJO_PRODUCT=public hostnames"\n))
    end
  end

  it 'does not upload to SecObserve unless asked to' do
    unit = catalogue.resource('file', '/etc/systemd/system/trivy-scan.service')
    expect(unit[:content]).not_to include('SO_URL')
  end

  context 'with SecObserve (trial)' do
    let(:params) do
      super().merge(secobserve_url: 'http://127.0.0.1:8103', remote_docker_scans: { 'nas' => 'ssh://nas-mgmt' })
    end

    it 'passes SO_URL to the Trivy, remote Trivy and Nuclei units' do
      ['trivy-scan', 'trivy-scan-nas', 'nuclei-scan'].each do |unit|
        content = catalogue.resource('file', "/etc/systemd/system/#{unit}.service")[:content]
        expect(content).to include("Environment=SO_URL=http://127.0.0.1:8103\nExecStart=")
      end
    end
  end

  context 'with SecObserve product groups' do
    # roles::services declares it on the SecObserve host.
    let(:pre_condition) { "exec { 'services-secobserve-healthcheck': command => '/bin/true' }" }
    let(:params) do
      super().merge(secobserve_url: 'http://127.0.0.1:8103', secobserve_hosts: { 'nuc' => 'Home server' })
    end

    it 'renders groups and one product per managed catalog entry on the listed hosts' do
      wanted = JSON.parse(catalogue.resource('file', '/etc/vuln-scan/secobserve-products.json')[:content])
      expect(wanted['groups'].keys).to contain_exactly('nuc host', 'external')
      expect(wanted['groups']['nuc host']).to eq('Home server')
      expect(wanted['products'].keys).to contain_exactly('example', 'backend-only', 'nuc-system', 'public')
      expect(wanted['products']['example']).to eq(
        'group' => 'nuc host',
        'description' => "Example app (services/example on nuc)\n\nhttps://example.mljr.eu",
      )
      expect(wanted['products']['public']['group']).to eq('external')
    end

    it 'provisions after the SecObserve backend is up, idempotently' do
      is_expected.to contain_exec('secobserve-provision').with(
        unless: %r{so-provision\.sh check /etc/vuln-scan/secobserve-products\.json},
        environment: ['SO_URL=http://127.0.0.1:8103'],
      ).that_requires('Exec[services-secobserve-healthcheck]')
    end
  end

  context 'pushing to SecObserve from another host' do
    let(:params) do
      super().merge(secobserve_url: 'http://127.0.0.1:19103', secobserve_user: 'import-mljr')
    end

    it 'logs in as its own account with the password from eyaml' do
      unit = catalogue.resource('file', '/etc/systemd/system/trivy-scan.service')
      expect(unit[:content]).to include("Environment=SO_URL=http://127.0.0.1:19103\n" \
                                        "Environment=SO_USER=import-mljr\n" \
                                        "Environment=SO_PASSWORD_FILE=/etc/vuln-scan/so-password\n")
      is_expected.to contain_file('/etc/vuln-scan/so-password').with(mode: '0600')
      is_expected.not_to contain_exec('secobserve-provision')
    end
  end

  context 'on the SecObserve host with remote importers' do
    let(:pre_condition) do
      "exec { ['services-secobserve-healthcheck', 'services-defectdojo-healthcheck']: command => '/bin/true' }"
    end
    let(:params) do
      super().merge(secobserve_url: 'http://127.0.0.1:8103', secobserve_hosts: { 'nuc' => 'x', 'mljr' => 'y' },
                    importers: ['mljr'])
    end

    it 'provisions the importer accounts after the product groups' do
      is_expected.to contain_file('/etc/vuln-scan/so-importers').with(mode: '0600')
      is_expected.to contain_exec('secobserve-importers').that_requires('Exec[secobserve-provision]')
    end
  end

  context 'on the DefectDojo host' do
    let(:params) { super().merge(enrich_enabled: true) }

    it 'runs the EPSS/KEV enrichment daily after the night scans' do
      service = catalogue.resource('file', '/etc/systemd/system/dd-enrich.service')
      timer = catalogue.resource('file', '/etc/systemd/system/dd-enrich.timer')

      expect(service[:content]).to include(
        'Environment=DOJO_URL=http://127.0.0.1:8101',
        'ExecStart=/usr/bin/bash /usr/local/libexec/vuln-scan/dd-enrich.sh',
        'Type=oneshot',
      )
      expect(timer[:content]).to include('OnCalendar=*-*-* 05:55:00', 'Persistent=true')
      is_expected.to contain_service('dd-enrich.timer').with(ensure: 'running', enable: true)
    end

    it 'reloads systemd when the enrichment units change' do
      reload = catalogue.resource('exec', 'trivy-scan-daemon-reload')
      expect(reload[:subscribe].map(&:to_s)).to include(
        'File[/etc/systemd/system/dd-enrich.service]',
        'File[/etc/systemd/system/dd-enrich.timer]',
      )
    end
  end
end
