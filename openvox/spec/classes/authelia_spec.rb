require 'spec_helper'

describe 'roles::authelia' do
  let(:hiera_config) { File.expand_path('../fixtures/authelia_hiera.yaml', __dir__) }

  def rendered_file(path)
    catalogue.resource('file', path)[:content]
  end

  it { is_expected.to compile.with_all_deps }

  it 'protects secret-bearing configuration and limits the listener to localhost' do
    manifest = File.read(File.expand_path('../../modules/roles/manifests/authelia.pp', __dir__))

    is_expected.to contain_file('/opt/authelia/configuration.yml').with(
      ensure: 'file',
      mode: '0600',
      notify: 'Exec[authelia-restart]',
    )
    expect(manifest).to match(/content\s*=>\s*Sensitive\(\$config_content\)/)
    expect(rendered_file('/opt/authelia/docker-compose.yml')).to include(
      '127.0.0.1:9091:9091',
    )
  end

  it 'keeps deny-by-default access control and only bypasses the login portal' do
    config = rendered_file('/opt/authelia/configuration.yml')

    expect(config).to include(
      'default_policy: deny',
      '- domain: "auth.mljr.eu"',
      'policy: bypass',
      '- domain: "*.mljr.eu"',
      'policy: one_factor',
    )
  end

  it 'accepts only the session cookie for forward auth and bans IPs, not users' do
    config = rendered_file('/opt/authelia/configuration.yml')

    expect(config).to include(
      "        authn_strategies:\n          - name: 'CookieSession'\n",
      "regulation:\n  modes:\n    - 'ip'\n",
    )
    expect(config).not_to include('HeaderAuthorization')
  end

  it 'does not regenerate users or restart Authelia on every apply' do
    is_expected.to contain_exec('authelia-users-database').with(
      creates: '/opt/authelia/users_database.yml',
      notify: 'Exec[authelia-restart]',
      require: 'File[/opt/authelia]',
    )
    is_expected.to contain_exec('authelia-restart').with(
      refreshonly: true,
      require: 'File[/opt/authelia/docker-compose.yml]',
    )
  end

  it 'renders OIDC clients and the claims policy only for clients that ask for it' do
    config = rendered_file('/opt/authelia/configuration.yml')

    expect(config).to include(
      "      - client_id: 'plain-app'",
      "      - client_id: 'token-app'",
      "        claims_policy: 'id-token-claims'",
      '    claims_policies:',
      '      id-token-claims:',
    )
    expect(config.scan('claims_policy:').length).to eq(1)
    expect(config.scan('token_endpoint_auth_method: client_secret_basic').length).to eq(1)
    expect(config.scan('token_endpoint_auth_method: client_secret_post').length).to eq(1)
    expect(config.index('claims_policies:')).to be < config.index('    clients:')
  end

  it 'renders a public client with PKCE and without a secret' do
    config = rendered_file('/opt/authelia/configuration.yml')
    cli = config[config.index("      - client_id: 'cli-app'")..]

    expect(cli).to include(
      '        public: true',
      '        require_pkce: true',
      '        pkce_challenge_method: S256',
      '        token_endpoint_auth_method: none',
      '        authorization_policy: two_factor',
    )
    expect(cli).to include("        audience:\n          - 'cli-api'")
    expect(config.scan('audience:').length).to eq(1)
    expect(cli).not_to include('client_secret')
    expect(config.scan('client_secret:').length).to eq(2)
  end

  it 'allows CORS only for the origins that clients ask for' do
    config = rendered_file('/opt/authelia/configuration.yml')

    expect(config).to include(
      "    cors:\n      endpoints: ['token', 'userinfo', 'revocation']\n      allowed_origins:\n        - 'https://cli.example.test'\n",
    )
    expect(config.scan('allowed_origins').length).to eq(1)
    expect(config.index('    cors:')).to be < config.index('    clients:')
  end

  it 'gives a client with id_token_lifespan a custom lifespan of its own' do
    config = rendered_file('/opt/authelia/configuration.yml')
    cli = config[config.index("      - client_id: 'cli-app'")..]

    expect(config).to include("    lifespans:\n      custom:\n        cli-app:\n          id_token: '12h'")
    expect(config.index('    lifespans:')).to be < config.index('    clients:')
    expect(cli).to include("        lifespan: 'cli-app'")
    expect(config.scan('lifespan:').length).to eq(1)
  end
end
