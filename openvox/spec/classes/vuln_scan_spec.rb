require 'json'
require 'spec_helper'

describe 'roles::vuln_scan' do
  let(:hiera_config) { File.expand_path('../fixtures/vuln_scan_hiera.yaml', __dir__) }
  let(:params) { { secobserve_url: 'http://127.0.0.1:8103' } }

  it { is_expected.to compile.with_all_deps }

  it 'has no DefectDojo leftovers (retired 2026-12-22)' do
    is_expected.not_to contain_file('/etc/systemd/system/dd-enrich.timer')
    ['trivy-scan', 'nuclei-scan'].each do |unit|
      expect(catalogue.resource('file', "/etc/systemd/system/#{unit}.service")[:content]).not_to include('DOJO')
    end
  end

  it 'schedules Nuclei around the Sunday maintenance windows and the 03:00 Nextcloud backup' do
    timer = catalogue.resource('file', '/etc/systemd/system/nuclei-scan.timer')
    expect(timer[:content]).to include(
      "OnCalendar=Mon..Fri,Sun *-*-* 23:00:00\nOnCalendar=Sat *-*-* 21:00:00\nPersistent=true",
    )
  end

  it 'purges scripts that left the module' do
    is_expected.to contain_file('/usr/local/libexec/vuln-scan').with(recurse: true, purge: true)
  end

  it 'gives Nuclei enough time at 50 requests/s, but ends before 03:00' do
    unit = catalogue.resource('file', '/etc/systemd/system/nuclei-scan.service')
    expect(unit[:content]).to include("TimeoutStartSec=3h45min\n")
  end

  it 'quotes the Nuclei product so systemd does not split it at a space' do
    unit = catalogue.resource('file', '/etc/systemd/system/nuclei-scan.service')
    expect(unit[:content]).to include(%(Environment="SO_PRODUCT=public"\n))
  end

  context 'with a product name that contains a space' do
    let(:params) { super().merge(nuclei_product: 'public hostnames') }

    it 'keeps the whole name in one assignment' do
      unit = catalogue.resource('file', '/etc/systemd/system/nuclei-scan.service')
      expect(unit[:content]).to include(%(Environment="SO_PRODUCT=public hostnames"\n))
    end
  end

  context 'with a remote Docker daemon' do
    let(:params) { super().merge(remote_docker_scans: { 'nas' => 'ssh://nas-mgmt' }) }

    it 'passes SO_URL and the scanned host to the Trivy, remote Trivy and Nuclei units' do
      ['trivy-scan', 'trivy-scan-nas', 'nuclei-scan'].each do |unit|
        content = catalogue.resource('file', "/etc/systemd/system/#{unit}.service")[:content]
        expect(content).to include("Environment=SO_URL=http://127.0.0.1:8103\nExecStart=")
      end
      remote = catalogue.resource('file', '/etc/systemd/system/trivy-scan-nas.service')[:content]
      expect(remote).to include(%(Environment="SCAN_HOST=nas"\n), "Environment=TRIVY_SCAN_HOST=false\n")
    end
  end

  context 'with SecObserve product groups' do
    # roles::services declares it on the SecObserve host.
    let(:pre_condition) { "exec { 'services-secobserve-healthcheck': command => '/bin/true' }" }
    let(:params) do
      super().merge(secobserve_hosts: { 'nuc' => 'Home server' })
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
      expect(wanted['rules']).to eq({})
    end

    context 'with product rules' do
      let(:params) do
        super().merge(secobserve_rules: {
                        'accept old binary' => { 'product' => 'example', 'new_status' => 'Risk accepted' },
                      })
      end

      it 'passes them to so-provision' do
        wanted = JSON.parse(catalogue.resource('file', '/etc/vuln-scan/secobserve-products.json')[:content])
        expect(wanted['rules']).to eq('accept old binary' => { 'product' => 'example', 'new_status' => 'Risk accepted' })
      end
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
      super().merge(secobserve_url: 'http://127.0.0.1:19103', secobserve_user: 'import-mljr', product: 'mljr')
    end

    it 'logs in as its own account with the password from eyaml' do
      unit = catalogue.resource('file', '/etc/systemd/system/trivy-scan.service')
      expect(unit[:content]).to include(%(Environment="SCAN_HOST=mljr"\n) +
                                        "Environment=SO_URL=http://127.0.0.1:19103\n" \
                                        "Environment=SO_USER=import-mljr\n" \
                                        "Environment=SO_PASSWORD_FILE=/etc/vuln-scan/so-password\n")
      is_expected.to contain_file('/etc/vuln-scan/so-password').with(mode: '0600')
      is_expected.not_to contain_exec('secobserve-provision')
    end
  end

  context 'on the SecObserve host with remote importers' do
    let(:pre_condition) { "exec { 'services-secobserve-healthcheck': command => '/bin/true' }" }
    let(:params) do
      super().merge(secobserve_hosts: { 'nuc' => 'x', 'mljr' => 'y' }, importers: ['mljr'])
    end

    it 'provisions the importer accounts after the product groups' do
      is_expected.to contain_file('/etc/vuln-scan/so-importers').with(mode: '0600')
      is_expected.to contain_exec('secobserve-importers').that_requires('Exec[secobserve-provision]')
    end
  end
end
