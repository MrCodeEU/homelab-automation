require 'spec_helper'

describe 'roles::defectdojo_teardown' do
  it { is_expected.to compile.with_all_deps }

  it 'removes the old importer password everywhere, but no data off the server' do
    is_expected.to contain_file('/etc/vuln-scan/dojo-password').with(ensure: 'absent')
    is_expected.not_to contain_exec('defectdojo-teardown')
  end

  context 'on the DefectDojo server' do
    let(:params) { { server: true } }

    it 'deletes containers and volumes only while the final dump exists' do
      is_expected.to contain_exec('defectdojo-teardown').with(
        onlyif: %r{^/bin/sh -c 'test -s /opt/backups/archive/defectdojo-final-2026-12-22\.sql\.gz && },
      )
      is_expected.to contain_exec('dd-enrich-teardown')
      is_expected.to contain_file('/etc/vuln-scan/importers').with(ensure: 'absent')
    end
  end
end
