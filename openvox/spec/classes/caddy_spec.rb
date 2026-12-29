require 'spec_helper'

describe 'roles::caddy' do
  let(:hiera_config) { File.expand_path('../fixtures/hiera.yaml', __dir__) }

  # The profile includes roles::base, which owns this prerequisite in
  # production. Keep this unit spec focused on the Caddy role's catalog.
  let(:pre_condition) { 'service { "firewalld": ensure => running }' }

  it { is_expected.to compile.with_all_deps }

  it 'opens the complete public HTTP/HTTPS/HTTP3 firewall surface' do
    is_expected.to contain_roles__firewalld__service('caddy-http').with(
      ensure: 'present',
      zone: 'public',
      service: 'http',
    )
    is_expected.to contain_roles__firewalld__service('caddy-https').with(
      ensure: 'present',
      zone: 'public',
      service: 'https',
    )
    is_expected.to contain_roles__firewalld__port('caddy-http3').with(
      ensure: 'present',
      zone: 'public',
      port: 443,
      protocol: 'udp',
    )
  end

  it 'redirects the retired deployment status page to Grafana and removes its files' do
    caddyfile = catalogue.resource('file', '/etc/caddy/Caddyfile.openvox-staging')[:content]
    expect(caddyfile).to include("deploy.mljr.eu {\n    redir https://grafana.mljr.eu/d/homelab-overview 301\n")
    expect(caddyfile).not_to include('file_server')
    is_expected.to contain_file('/opt/caddy').with(ensure: 'absent', force: true)
  end

  it 'renders no vhost for catalog entries whose DNS points elsewhere (caddy_vhost: false)' do
    is_expected.not_to contain_file('/etc/caddy/conf.d.openvox-staging/dns-elsewhere.caddy')
    is_expected.to contain_file('/etc/caddy/conf.d.openvox-staging/remote-https.caddy')
  end

  it 'keeps generated snippets in an isolated, reconciled directory' do
    is_expected.to contain_file('/etc/caddy/conf.d.openvox-staging').with(
      ensure: 'directory',
      mode: '0755',
      recurse: true,
      purge: true,
      require: 'Exec[caddy-dirs]',
    )
  end

  it 'reloads systemd only after a service override changes' do
    is_expected.to contain_file('/etc/systemd/system/caddy.service.d/override.conf').with(
      notify: 'Exec[caddy-restart-on-override]',
    )
    is_expected.to contain_exec('caddy-restart-on-override').with(
      refreshonly: true,
      require: 'Exec[caddy-dirs]',
    )
  end

  it 'validates staged configuration before promotion and service reconciliation' do
    validation_requirements = catalogue.resource('exec', 'caddy-validate')[:require].map(&:ref)
    expect(validation_requirements).to include(
      'File[/etc/caddy/conf.d.openvox-staging]',
      'File[/etc/caddy/conf.d.openvox-staging/000-snippets.caddy]',
      'File[/etc/caddy/Caddyfile.openvox-staging]',
      'Exec[caddy-restart-on-override]',
    )
    is_expected.to contain_exec('caddy-promote').with(
      require: 'Exec[caddy-validate]',
    )
    is_expected.to contain_exec('caddy-service').with(
      require: 'Exec[caddy-promote]',
    )
    is_expected.to contain_exec('caddy-healthcheck').with(
      require: 'Exec[caddy-service]',
    )
  end

  it 'redirects www to the apex, keeping path and query, logging to its own file' do
    content = catalogue.resource('file', '/etc/caddy/Caddyfile.openvox-staging')[:content]
    www = content[%r{^www\.mljr\.eu \{\n.*?^\}\n}m]
    expect(www).to include("    redir https://mljr.eu{uri} permanent\n")
    expect(www).to include('log www {')
  end

  context 'log rotation' do
    let(:conf) { catalogue.resource('file', '/etc/logrotate-caddy.conf')[:content] }

    it 'leaves rotation to logrotate: SELinux lets httpd_t append, not rename' do
      snippet = catalogue.resource('file', '/etc/caddy/conf.d.openvox-staging/local-authelia.caddy')[:content]
      caddyfile = catalogue.resource('file', '/etc/caddy/Caddyfile.openvox-staging')[:content]
      [snippet, caddyfile].each do |c|
        expect(c).to include('roll_disabled')
        expect(c).not_to match(%r{roll_size|roll_keep})
      end
    end

    it 'rotates every Caddy log by copytruncate as caddy, uncompressed' do
      expect(conf).to match(%r{^/var/log/caddy/access\.log( \{)?$})
      expect(conf).to match(%r{^/var/log/caddy/deploy\.log( \{)?$})
      expect(conf).to match(%r{^/var/log/caddy/local-authelia\.log( \{)?$})
      expect(conf).to match(%r{^    su caddy caddy$})
      expect(conf).to match(%r{^    size 100M$})
      expect(conf).to match(%r{^    rotate 3$})
      expect(conf).to match(%r{^    maxage 7$})
      expect(conf).to match(%r{^    copytruncate$})
      expect(conf).to match(%r{^    nocompress$})
      expect(conf).not_to include('*')
    end

    it 'runs logrotate hourly with its own state file' do
      is_expected.to contain_file('/etc/systemd/system/caddy-logrotate.service')
        .with_content(%r{ExecStart=/usr/sbin/logrotate -s /var/lib/logrotate/caddy.status /etc/logrotate-caddy.conf})
      is_expected.to contain_file('/etc/systemd/system/caddy-logrotate.timer').with_content(%r{OnCalendar=hourly})
      is_expected.to contain_service('caddy-logrotate.timer').with(ensure: 'running', enable: true)
      is_expected.to contain_file('/etc/caddy/logrotate.conf').with_ensure('absent')
    end
  end

  context 'without a custom build (the default)' do
    it 'runs the packaged binary and removes any leftover custom one' do
      is_expected.not_to contain_exec('caddy-custom-binary')
      is_expected.to contain_file('/usr/local/bin/caddy-crowdsec').with(
        ensure: 'absent',
        notify: 'Exec[caddy-restart-on-override]',
      )
      is_expected.to contain_file('/etc/systemd/system/caddy.service.d/override.conf')
        .without_content(%r{ExecStart=})
      is_expected.to contain_exec('caddy-validate').with(
        environment: ['CADDY_BIN=/usr/bin/caddy'],
      )
    end
  end

  context 'with a custom build pinned in hiera' do
    let(:sha) { 'ebd5a88596a13c4aa6148e679fa08e1814789131e0349a53631219884b0431c9' }
    let(:params) { { custom_build: { 'tag' => 'caddy-v2.11.7-crowdsec-v0.14.1-b38ae651', 'sha256' => sha } } }

    it { is_expected.to compile.with_all_deps }

    it 'installs the pinned release before the unit override and restarts Caddy' do
      is_expected.to contain_exec('caddy-custom-binary').with(
        command: '/usr/local/libexec/openvox-caddy/custom-binary-apply.sh',
        provider: 'shell',
        before: 'File[/etc/systemd/system/caddy.service.d/override.conf]',
        notify: 'Exec[caddy-restart-on-override]',
        environment: [
          'CADDY_CUSTOM_BIN=/usr/local/bin/caddy-crowdsec',
          'CADDY_CUSTOM_TAG=caddy-v2.11.7-crowdsec-v0.14.1-b38ae651',
          "CADDY_CUSTOM_SHA256=#{sha}",
          'CADDY_CUSTOM_ZITI=false',
        ],
      )
      is_expected.not_to contain_file('/usr/local/bin/caddy-crowdsec')
    end

    it 'skips the install only when the pinned checksum and SELinux type already match' do
      guard = catalogue.resource('exec', 'caddy-custom-binary')[:unless]
      expect(guard).to include(sha)
      expect(guard).to include('httpd_exec_t')
      expect(guard).not_to include('custom-binary-check.sh')
    end

    it 'points ExecStart and ExecReload at the custom binary and validates with it' do
      is_expected.to contain_file('/etc/systemd/system/caddy.service.d/override.conf')
        .with_content(%r{^ExecStart=$})
        .with_content(%r{^ExecStart=/usr/local/bin/caddy-crowdsec run --environ --config /etc/caddy/Caddyfile$})
        .with_content(%r{^ExecReload=/usr/local/bin/caddy-crowdsec reload --config /etc/caddy/Caddyfile --force$})
      is_expected.to contain_exec('caddy-validate').with(
        environment: ['CADDY_BIN=/usr/local/bin/caddy-crowdsec'],
      )
    end

    context 'with a malformed checksum' do
      let(:params) { { custom_build: { 'tag' => 'x', 'sha256' => 'abc' } } }

      it { is_expected.to compile.and_raise_error(%r{custom_build}) }
    end
  end

  context 'Ziti transport' do
    let(:hiera_config) { File.expand_path('../fixtures/caddy_ziti_hiera.yaml', __dir__) }
    let(:custom) do
      { 'tag' => 'caddy-v2.11.9-crowdsec-v0.15.0-5b1be5e7',
        'sha256' => 'c632c9554c78b5aa81609b84c7b5e5ad71fb63d66b80fab33129c9ae26f1676b' }
    end
    let(:snippet) { catalogue.resource('file', '/etc/caddy/conf.d.openvox-staging/ziti-upstream.caddy')[:content] }

    context 'disabled (the default)' do
      it 'fails: a service on another host has no other transport' do
        is_expected.to compile.and_raise_error(%r{ziti-upstream \(host nuc\) has no transport from mljr's Caddy})
      end
    end

    context 'enabled without a custom build' do
      let(:params) { { ziti_transport: true } }

      it { is_expected.to compile.and_raise_error(%r{needs roles::caddy::custom_build}) }
    end

    context 'enabled with a custom build' do
      let(:params) { { custom_build: custom, ziti_transport: true } }

      it { is_expected.to compile.with_all_deps }

      it 'dials the Ziti intercept address as caddy-mljr' do
        expect(snippet).to include(
          "    reverse_proxy ziti-upstream.nuc.int.mljr.eu:3001 {\n" \
          "        transport ziti {\n" \
          "            identity /etc/caddy/ziti/caddy-mljr.json\n" \
          "        }\n" \
          "    }\n",
        )
        expect(snippet).not_to include('tail33930')
      end

      it 'dials the staging vhost over Ziti on the staging host' do
        expect(snippet).to include(
          "ziti.dev.example.test {\n",
        )
        expect(snippet).to include(
          "    reverse_proxy ziti-upstream-staging.nuc.int.mljr.eu:13001 {\n" \
          "        transport ziti {\n" \
          "            identity /etc/caddy/ziti/caddy-mljr.json\n" \
          "        }\n" \
          "    }\n",
        )
      end

      it 'resolves a catalog: reference to the Ziti upstream' do
        ref = catalogue.resource('file', '/etc/caddy/conf.d.openvox-staging/catalog-ref.caddy')[:content]
        expect(ref).to include(
          "    handle_path /zu* {\n" \
          "        reverse_proxy ziti-upstream.nuc.int.mljr.eu:3001 {\n" \
          "            transport ziti {\n" \
          "                identity /etc/caddy/ziti/caddy-mljr.json\n" \
          "            }\n" \
          "        }\n" \
          "    }\n",
        )
        expect(ref).to include('reverse_proxy localhost:3003')
      end

      it 'puts the Ziti transport first in the block form of a catalog: reference' do
        block = catalogue.resource('file', '/etc/caddy/conf.d.openvox-staging/catalog-block-ref.caddy')[:content]
        expect(block).to include(
          "    reverse_proxy ziti-upstream.nuc.int.mljr.eu:3001 {\n" \
          "        transport ziti {\n" \
          "            identity /etc/caddy/ziti/caddy-mljr.json\n" \
          "        }\n" \
          "        request_buffers 16m\n" \
          "    }\n",
        )
        expect(block).not_to include('localhost:3004')
      end

      it 'puts only the staging vhost of a ziti_staging entry on Ziti' do
        stage = catalogue.resource('file', '/etc/caddy/conf.d.openvox-staging/ziti-staging-only.caddy')[:content]
        expect(stage).to include('reverse_proxy localhost:3002')
        expect(stage).to include('reverse_proxy ziti-staging-only-staging.nuc.int.mljr.eu:13002 {')
        expect(stage).not_to include('tail33930')
      end

      it 'rotates the staging logs too' do
        conf = catalogue.resource('file', '/etc/logrotate-caddy.conf')[:content]
        expect(conf).to match(%r{^/var/log/caddy/ziti-upstream-staging\.log( \{)?$})
        expect(conf).to match(%r{^/var/log/caddy/ziti-staging-only-staging\.log( \{)?$})
      end

      it 'makes the binary install require the ziti transport' do
        expect(catalogue.resource('exec', 'caddy-custom-binary')[:environment]).to include('CADDY_CUSTOM_ZITI=true')
      end

      it 'keeps the identity directory root:caddy 0750' do
        is_expected.to contain_file('/etc/caddy/ziti').with(ensure: 'directory', owner: 'root', group: 'caddy', mode: '0750')
      end
    end
  end

  context 'a service on another host without ziti_via_caddy' do
    let(:hiera_config) { File.expand_path('../fixtures/caddy_no_transport_hiera.yaml', __dir__) }
    let(:params) do
      { custom_build: { 'tag' => 'caddy-v2.11.7-crowdsec-v0.14.1-17a1e5a5',
                        'sha256' => 'c67e050c3fc66ece9c39332ea2f963b8edfa3e44444b0ff38391ffcfd1a7e6c6' },
        ziti_transport: true }
    end

    it { is_expected.to compile.and_raise_error(%r{tailnet-only \(host nuc\) has no transport.*no Tailscale fallback}) }
  end

  context 'Authelia with open paths (caddy_auth_bypass)' do
    it 'protects everything except the listed paths' do
      snippet = catalogue.resource('file', '/etc/caddy/conf.d.openvox-staging/open-paths.caddy')[:content]
      expect(snippet).to include("    @authelia_protected not path /status/* /api/push/*\n    import authelia_auth_protected\n")
      expect(snippet).not_to include("    import authelia_auth\n")
      shared = catalogue.resource('file', '/etc/caddy/conf.d.openvox-staging/000-snippets.caddy')[:content]
      shared = shared.unwrap if shared.respond_to?(:unwrap)
      expect(shared).to include('forward_auth @authelia_protected http://localhost:9091 {')
    end

    it "closes idle Authelia connections before Authelia's 6 s read timeout" do
      shared = catalogue.resource('file', '/etc/caddy/conf.d.openvox-staging/000-snippets.caddy')[:content]
      shared = shared.unwrap if shared.respond_to?(:unwrap)
      expect(shared).to include("(authelia_transport) {\n    transport http {\n        keepalive 5s\n")
      expect(shared.scan("        import authelia_transport\n").size).to eq(2)
    end

    it 'keeps plain Authelia for services without open paths' do
      snippet = catalogue.resource('file', '/etc/caddy/conf.d.openvox-staging/secret-upstream.caddy')[:content]
      expect(snippet).to include("    import authelia_auth\n")
      expect(snippet).not_to include('authelia_protected')
    end
  end

  context 'upstream secrets (caddy_upstream_secret)' do
    it 'keeps them in a root:caddy 0640 env file and sends them from the vhost' do
      is_expected.to contain_file('/etc/caddy/upstream-secrets.env').with(
        owner: 'root',
        group: 'caddy',
        mode: '0640',
        show_diff: false,
        notify: 'Exec[caddy-restart-on-override]',
      )
      env = catalogue.resource('file', '/etc/caddy/upstream-secrets.env')[:content]
      env = env.unwrap if env.respond_to?(:unwrap)
      expect(env).to match(%r{^UPSTREAM_SECRET_SECRET_UPSTREAM=})
      is_expected.to contain_file('/etc/systemd/system/caddy.service.d/override.conf')
        .with_content(%r{^EnvironmentFile=/etc/caddy/upstream-secrets\.env$})
      snippet = catalogue.resource('file', '/etc/caddy/conf.d.openvox-staging/secret-upstream.caddy')[:content]
      expect(snippet).to include("reverse_proxy localhost:8446 {\n        header_up X-Upstream-Secret {env.UPSTREAM_SECRET_SECRET_UPSTREAM}\n    }")
      expect(snippet).not_to match(%r{X-Upstream-Secret [^\{]})
    end
  end

  context 'AppSec' do
    let(:sha) { 'ebd5a88596a13c4aa6148e679fa08e1814789131e0349a53631219884b0431c9' }
    let(:custom) { { 'tag' => 'caddy-v2.11.7-crowdsec-v0.14.1-b38ae651', 'sha256' => sha } }

    context 'disabled (the default)' do
      it 'renders no AppSec config even for catalog entries that opt in' do
        expect(catalogue.resource('file', '/etc/caddy/Caddyfile.openvox-staging')[:content]).not_to include('crowdsec')
        snippet = catalogue.resource('file', '/etc/caddy/conf.d.openvox-staging/appsec-log.caddy')[:content]
        expect(snippet).not_to include('route {')
        expect(snippet).not_to include('X-Appsec-Mode')
        is_expected.not_to contain_file('/etc/caddy/crowdsec.env')
      end
    end

    context 'enabled without a custom build' do
      let(:params) { { appsec_enabled: true } }

      it { is_expected.to compile.and_raise_error(%r{needs roles::caddy::custom_build}) }
    end

    context 'enabled with a custom build' do
      let(:params) { { custom_build: custom, appsec_enabled: true } }

      it { is_expected.to compile.with_all_deps }

      it 'keeps the bouncer key out of the Caddyfile and in a root:caddy 0640 env file' do
        is_expected.to contain_file('/etc/caddy/crowdsec.env').with(
          owner: 'root',
          group: 'caddy',
          mode: '0640',
          show_diff: false,
          notify: 'Exec[caddy-restart-on-override]',
        )
        is_expected.to contain_file('/etc/systemd/system/caddy.service.d/override.conf')
          .with_content(%r{^EnvironmentFile=/etc/caddy/crowdsec\.env$})
        caddyfile = catalogue.resource('file', '/etc/caddy/Caddyfile.openvox-staging')[:content]
        expect(caddyfile).to include('api_key {env.CROWDSEC_BOUNCER_KEY}')
        expect(caddyfile).to include('appsec_url http://127.0.0.1:7422', 'appsec_fail_open', 'appsec_timeout 2s')
        # appsec before Authelia's forward_auth, the mode header before appsec
        expect(caddyfile).to include("order request_header before basic_auth\n    order appsec after request_header")
      end

      it 'opts vhosts in per catalog entry and fixes the mode server-side' do
        log = catalogue.resource('file', '/etc/caddy/conf.d.openvox-staging/appsec-log.caddy')[:content]
        expect(log).to include("    request_header -X-Appsec-Mode\n    appsec\n")
        expect(log).not_to include('X-Appsec-Mode block')

        blk = catalogue.resource('file', '/etc/caddy/conf.d.openvox-staging/appsec-block.caddy')[:content]
        expect(blk).to include('request_header X-Appsec-Mode block')
        expect(blk).to include('@appsec_inspect not path /upload/* /dav/*', 'appsec @appsec_inspect')

        other = catalogue.resource('file', '/etc/caddy/conf.d.openvox-staging/remote-https.caddy')[:content]
        expect(other).not_to include('route {')
      end
    end
  end
end
