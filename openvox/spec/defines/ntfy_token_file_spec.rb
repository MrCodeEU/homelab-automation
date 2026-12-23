require 'spec_helper'

describe 'roles::ntfy_token_file' do
  let(:hiera_config) { File.expand_path('../fixtures/ntfy_auth_hiera.yaml', __dir__) }

  context 'with the token in eyaml' do
    let(:title) { 'deploy' }
    let(:params) { { host: 'nuc' } }

    it 'writes a root-only Authorization header for curl -H @file' do
      is_expected.to contain_file('/etc/ntfy-tokens').with(mode: '0700')
      file = catalogue.resource('file', '/etc/ntfy-tokens/deploy.header')
      expect(file[:mode]).to eq('0600')
      expect(file[:show_diff]).to be(false)
      expect(file[:content]).to eq("Authorization: Bearer tk_aaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n")
    end
  end

  context 'without the token' do
    let(:title) { 'backup' }
    let(:params) { { host: 'nuc' } }

    it 'writes an empty file, so curl stays anonymous' do
      expect(catalogue.resource('file', '/etc/ntfy-tokens/backup.header')[:content]).to eq('')
    end
  end
end
