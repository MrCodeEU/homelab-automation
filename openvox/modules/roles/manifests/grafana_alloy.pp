# Port of ansible/roles/grafana-alloy (cross-checked against its
# already-verified migration/spot port, commit f564e59). rocky (mljr,
# nuc) + ugreen - nas/wd-mycloud stay on services/nas-alloy and
# roles/wd-mycloud-node-exporter respectively, untouched by this role.
#
# config.alloy.epp is a direct EPP port of config.alloy.j2 (5 host-
# conditional blocks: mljr-only crowdsec scrape, ugreen+nuc smartctl
# scrape, nuc-only homeassistant scrape gated on a token being set,
# nuc-only wd_mycloud remote scrape, mljr-only caddy log path).
# Rendered output verified byte-exact against all 3 real production
# config.alloy files before writing this class.
#
# Real idempotent container management, not roles::glance's
# always-recreate shortcut: recreates only when the config content
# changed (tracked via a stored hash marker) or the pulled image
# digest differs from what's running - same logic already proven live
# by the spot port. NOTE: since the stored hash marker is new
# bookkeeping this port introduces, the very first real apply always
# recreates the container once even though production's existing
# config already matches byte-exact - expected, one-time, low-risk for
# a monitoring agent (brief metrics/log gap, no user-facing service).
class roles::grafana_alloy (
  String $hostname,
  String $docker_root         = '/var/lib/docker',
  # Rocky hosts get python3-docker from roles::base's own
  # base-python3-docker exec (already included ahead of this class on
  # both mljr/nuc in site.pp) - only ugreen (no roles::base) needs its
  # own install here. Community.docker's actual Ansible task installs
  # this everywhere for self-containment, but declaring the same
  # dependency twice in one Puppet catalog would be redundant, not
  # self-contained.
  Boolean $manage_docker_sdk  = false,
  # Defaults for nuc itself, where VictoriaMetrics and Loki run (was nuc's
  # Tailscale IP). Other hosts point them at their Ziti proxy (node hiera).
  String $prometheus_remote_write_url = 'http://127.0.0.1:19090/api/v1/write',
  String $loki_push_url               = 'http://127.0.0.1:3100/loki/api/v1/push',
) {
  if $manage_docker_sdk {
    package { 'python3-docker':
      ensure => installed,
    }
  }

  # Only nuc can render the Home Assistant scrape. Do not look up this
  # credential on mljr or ugreen: per-host eyaml files are intended to
  # constrain which host can decrypt which secret. Empty string (the secret
  # not being set) becomes undef, not Sensitive(''), matching the Ansible
  # template's own truthy check
  # (`secrets.homeassistant.token is defined and secrets.homeassistant.token`) -
  # an empty Sensitive value would still satisfy the EPP's NotUndef
  # gate and wrongly emit the homeassistant scrape block with a blank
  # bearer_token.
  if $hostname == 'nuc' {
    $homeassistant_token_raw = lookup('vault_homeassistant_token', { 'default_value' => '' })
    $homeassistant_token = $homeassistant_token_raw ? {
      ''      => undef,
      default => Sensitive($homeassistant_token_raw),
    }
  } else {
    $homeassistant_token = undef
  }

  # Kuma's /metrics needs the API key as the basic-auth password. Same
  # nuc-only scoping as the Home Assistant token above: the key lives only in
  # nuc's per-host eyaml, so mljr/ugreen must not even look it up. History in
  # VictoriaMetrics is what lets healthreport report downtime between runs.
  if $hostname == 'nuc' {
    $kuma_api_key_raw = lookup('vault_kuma_api_key', { 'default_value' => '' })
    $kuma_api_key = $kuma_api_key_raw ? {
      ''      => undef,
      default => Sensitive($kuma_api_key_raw),
    }
  } else {
    $kuma_api_key = undef
  }

  $work_dir = '/usr/local/libexec/openvox-grafana-alloy'

  file { $work_dir:
    ensure  => directory,
    mode    => '0755',
    recurse => true,
    purge   => true,
    source  => 'puppet:///modules/roles/grafana_alloy',
  }

  file { ['/opt/grafana-alloy', '/opt/grafana-alloy/data']:
    ensure => directory,
    mode   => '0755',
  }

  # Textfile collector input (config.alloy): host-side programs drop
  # <name>.prom here, e.g. deploy-agent. Present on every Alloy host so the
  # collector never reports a missing directory.
  file { '/var/lib/node-textfile':
    ensure => directory,
    mode   => '0755',
  }

  # Sensitive-wrapped so the homeassistant bearer token never leaks
  # into noop/--show_diff output or logs - same precedent as
  # roles::authelia/roles::crowdsec_firewall_bouncer's own config files.
  file { '/opt/grafana-alloy/config.alloy':
    ensure  => file,
    mode    => '0644',
    content => Sensitive(epp('roles/grafana_alloy/config.alloy.epp', {
      'hostname'                    => $hostname,
      'prometheus_remote_write_url' => $prometheus_remote_write_url,
      'loki_push_url'               => $loki_push_url,
      'homeassistant_token'         => $homeassistant_token,
      'kuma_api_key'                => $kuma_api_key,
    })),
    require => File['/opt/grafana-alloy'],
  }

  exec { 'grafana-alloy-run':
    command     => "${work_dir}/run-apply.sh",
    unless      => "${work_dir}/run-check.sh",
    path        => ['/usr/bin', '/bin'],
    environment => ["ALLOY_DOCKER_ROOT=${docker_root}"],
    require     => [File['/opt/grafana-alloy/config.alloy'], File['/opt/grafana-alloy/data'], File[$work_dir]],
  }

  # A bind mount pins the inode of containerd.sock. When containerd restarts
  # it replaces that socket, leaving cAdvisor in the existing Alloy container
  # permanently unable to collect container metrics. Restarting the container
  # remounts the current socket; the path unit makes this self-healing rather
  # than waiting for a future Puppet run. /run/systemd/private has the same
  # problem, but a path unit cannot catch it: a systemd update
  # (daemon-reexec) recreates the socket while systemd itself, and with it
  # the inotify watch, is down (nuc 2026-12-18; nuc and mljr 2026-12-23,
  # the collector failed until Alloy was restarted by hand). So run-apply.sh
  # mounts the whole /run/systemd directory instead, which always shows the
  # current socket.
  file { '/etc/systemd/system/grafana-alloy-containerd-remount.service':
    ensure  => file,
    mode    => '0644',
    content => "[Unit]\nDescription=Remount the containerd socket for Grafana Alloy\nAfter=containerd.service docker.service\nWants=containerd.service docker.service\n\n[Service]\nType=oneshot\nExecStart=/usr/bin/docker restart grafana-alloy\n",
    notify  => Exec['grafana-alloy-systemd-reload'],
    require => Exec['grafana-alloy-run'],
  }

  file { '/etc/systemd/system/grafana-alloy-containerd-remount.path':
    ensure  => file,
    mode    => '0644',
    content => "[Unit]\nDescription=Watch for containerd socket replacement\n\n[Path]\nPathChanged=/run/containerd/containerd.sock\nUnit=grafana-alloy-containerd-remount.service\n\n[Install]\nWantedBy=multi-user.target\n",
    notify  => Exec['grafana-alloy-systemd-reload'],
  }

  exec { 'grafana-alloy-systemd-reload':
    command     => '/usr/bin/systemctl daemon-reload',
    refreshonly => true,
  }

  # subscribe: a running path unit only watches a new PathChanged= after a
  # restart.
  service { 'grafana-alloy-containerd-remount.path':
    ensure    => running,
    enable    => true,
    subscribe => File['/etc/systemd/system/grafana-alloy-containerd-remount.path'],
    require   => Exec['grafana-alloy-systemd-reload'],
  }

  # Home Assistant core log -> file -> Alloy (job "homeassistant"), nuc
  # only, same token gate as the metrics scrape. See ha-log-follow.sh.
  if $homeassistant_token =~ NotUndef {
    file { ['/etc/ha-log-follow', '/var/log/homeassistant']:
      ensure => directory,
      mode   => '0700',
    }

    # Alloy skips a file source whose file does not exist when it starts
    # ("failed to create source, skipping") and does not retry, so on the
    # first deploy it started before the follower had written anything.
    # Create the (empty) file before Alloy runs; ensure => file without
    # content never touches what the follower wrote.
    file { '/var/log/homeassistant/core.log':
      ensure => file,
      mode   => '0644',
      before => Exec['grafana-alloy-run'],
    }

    file { '/etc/ha-log-follow/auth-header':
      ensure  => file,
      mode    => '0600',
      content => Sensitive("Authorization: Bearer ${homeassistant_token.unwrap}\n"),
      notify  => Service['ha-log-follow'],
    }

    file { '/etc/systemd/system/ha-log-follow.service':
      ensure  => file,
      mode    => '0644',
      content => "[Unit]\nDescription=Stream the Home Assistant core log to /var/log/homeassistant/core.log\nAfter=network-online.target\nWants=network-online.target\n\n[Service]\nEnvironment=HA_URL=http://192.168.50.31:8123\nExecStart=${work_dir}/ha-log-follow.sh\nRestart=always\nRestartSec=30\n\n[Install]\nWantedBy=multi-user.target\n",
      notify  => [Exec['grafana-alloy-systemd-reload'], Service['ha-log-follow']],
    }

    # copytruncate: the follower keeps its file descriptor open.
    file { '/etc/logrotate.d/homeassistant-core':
      ensure  => file,
      mode    => '0644',
      content => "/var/log/homeassistant/core.log {\n  daily\n  rotate 3\n  maxsize 50M\n  compress\n  delaycompress\n  copytruncate\n  missingok\n  notifempty\n}\n",
    }

    service { 'ha-log-follow':
      ensure    => running,
      enable    => true,
      require   => [File[$work_dir], File['/var/log/homeassistant'], Exec['grafana-alloy-systemd-reload']],
      subscribe => File[$work_dir],
    }
  }

  exec { 'grafana-alloy-remount-current-containerd-socket':
    command     => '/usr/bin/docker restart grafana-alloy',
    refreshonly => true,
    subscribe   => File['/etc/systemd/system/grafana-alloy-containerd-remount.service'],
    require     => Exec['grafana-alloy-run'],
  }
}
