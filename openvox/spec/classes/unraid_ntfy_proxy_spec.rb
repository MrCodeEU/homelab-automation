require 'spec_helper'

describe 'roles::unraid_ntfy_proxy' do
  let(:hiera_config) { File.expand_path('../fixtures/ntfy_auth_hiera.yaml', __dir__) }

  it { is_expected.to compile.with_all_deps }

  it 'writes the nas token header on nuc and copies it before touching the agent' do
    is_expected.to contain_roles__ntfy_token_file('nas').with(host: 'nas')
    is_expected.to contain_file('/etc/ntfy-tokens/nas.header').with(mode: '0600')
    is_expected.to contain_exec('unraid-ntfy-header').with(
      command: %r{header-apply\.sh},
      unless: %r{header-check\.sh},
      require: ['File[/usr/local/libexec/openvox-unraid-ntfy]', 'Roles::Ntfy_token_file[nas]'],
    )
    is_expected.to contain_exec('unraid-ntfy-agent').with(
      command: %r{agent-apply\.sh},
      unless: %r{agent-check\.sh},
      require: 'Exec[unraid-ntfy-header]',
    )
  end
end
