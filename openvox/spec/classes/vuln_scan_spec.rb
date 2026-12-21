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
