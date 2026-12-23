require 'spec_helper'

describe 'roles::ntfy_auth' do
  let(:hiera_config) { File.expand_path('../fixtures/ntfy_auth_hiera.yaml', __dir__) }
  let(:topics) { ['home', 'deployment'] }
  let(:users) do
    {
      'owner' => { 'read' => 'all' },
      'ha' => { 'read_write' => ['home'], 'tokens' => ['ha'] },
      'deploy' => { 'write' => ['deployment'], 'tokens' => ['nuc', 'mljr', 'ugreen'] },
    }
  end

  it 'declares users, per-user grants, anonymous grants and the tokens that exist' do
    is_expected.to run.with_params(topics, users, true).and_return(
      'auth_users' => 'owner:$2a$10$ownerownerownerownerowuJ1n3l1uOq3E2bJ2c2O3m0f2k1l0aa:user,' \
                      'ha:$2a$10$appappappappappappappaeJ1n3l1uOq3E2bJ2c2O3m0f2k1l0bb:user,' \
                      'deploy:$2a$10$appappappappappappappaeJ1n3l1uOq3E2bJ2c2O3m0f2k1l0bb:user',
      'auth_access' => 'owner:home:ro,owner:deployment:ro,ha:home:rw,deploy:deployment:wo,' \
                       '*:home:rw,*:deployment:rw',
      # ha's token and deploy's ugreen token have no secret yet: left out.
      'auth_tokens' => 'deploy:tk_aaaaaaaaaaaaaaaaaaaaaaaaaaaaa:nuc,deploy:tk_bbbbbbbbbbbbbbbbbbbbbbbbbbbbb:mljr',
    )
  end

  it 'drops the anonymous grants at cutover' do
    result = subject.execute(topics, users, false)
    expect(result['auth_access']).not_to include('*:')
  end

  it 'refuses a value that would break the single-quoted .env line' do
    is_expected.to run.with_params(["it's"], { 'owner' => { 'read' => 'all' } }, true)
      .and_raise_error(%r{contains a quote or comma})
  end
end
