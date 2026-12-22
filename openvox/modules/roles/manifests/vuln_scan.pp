# Nightly vulnerability scanning, imported into DefectDojo (roles::services'
# `defectdojo` service) for deduplication and triage.
#   - Trivy (from its official, pinned container) scans every running
#     container image and the host OS packages, on every host that includes
#     this class.
#   - Nuclei (likewise) scans every public hostname in the services catalog
#     from this host's internet connection, the outside view. nuc only
#     ($nuclei_enabled), the other hosts would repeat the same scan.
#
#   - Hosts that can't run a timer of their own (Unraid) are scanned from
#     here: $remote_docker_scans maps a DefectDojo product name to a
#     DOCKER_HOST (ssh://...), so Trivy runs on that host's Docker daemon
#     while the script, the timer and the import stay on this host.
#     Containers only, there is no host package scan.
#
# The scripts live under files/vuln_scan/. DefectDojo is reached at
# $dojo_url: 127.0.0.1 on nuc, elsewhere the host's Ziti proxy
# (services/ziti-proxy*, service defectdojo). Two ways to authenticate:
#   - On the DefectDojo host (nuc): the admin password from
#     /opt/defectdojo/.env, no extra secret.
#   - On every other host: a least-privilege importer account, set with
#     $dojo_user. The account is created on the DefectDojo host from
#     $importers (one name per remote host); it can import into its own
#     product and do nothing else. Its password is the same value in both
#     hosts' eyaml: vault_dojo_import_<name>_password on the DefectDojo
#     host, vault_dojo_import_password on the importing host.
#
# Parameter named $scan_schedule, not $schedule - the latter collides with
# Puppet's own `schedule` metaparameter (same gotcha as
# roles::homepage_data_sync).
class roles::vuln_scan (
  String $dojo_url,
  # Matches the DefectDojo product the reports land in.
  String $product       = $facts['networking']['hostname'],
  # Pin on purpose: a Trivy bump can change the report format. Check
  # DefectDojo's Trivy parser before raising it.
  String $trivy_image   = 'ghcr.io/aquasecurity/trivy:0.76.1',
  # After the 03:00 backups, before the 06:15 health report.
  String $scan_schedule = '*-*-* 05:00:00',
  # Pin on purpose, same reasoning as $trivy_image (the JSONL format).
  String $nuclei_image  = 'docker.io/projectdiscovery/nuclei:v3.11.1',
  # DefectDojo product for the outside view (not a host).
  # DefectDojo product for the Nuclei results. The unit used to pass
  # 'public hostnames' unquoted, so systemd set 'public' and every import
  # since the start went there; keep that name.
  String $nuclei_product  = 'public',
  Boolean $nuclei_enabled = true,
  # Network-only, so it can run in the quiet window before the backups;
  # Trivy is disk-heavy and runs after them. A run takes ~90 min and must
  # end before Nextcloud AIO's daily backup (03:00, stops Nextcloud, so the
  # scan saw 502s there) and must not overlap the Sunday maintenance
  # windows (nuc 01:00 reboots and would kill it, mljr 01:30). Hence 00:30
  # Monday-Saturday, and Saturday 22:30 instead of Sunday 00:30. One
  # OnCalendar= line per entry.
  Array[String, 1] $nuclei_schedule = ['Mon..Sat *-*-* 00:30:00', 'Sat *-*-* 22:30:00'],
  # DefectDojo host only: hosts that push scans here. Each gets an account
  # import-<name> and a product <name>.
  Array[String] $importers = [],
  # product name => DOCKER_HOST, e.g. { nas => 'ssh://nas-mgmt' }.
  # Use the FQDN: that is the name already in root's known_hosts.
  Hash[String, String] $remote_docker_scans = {},
  # Staggered after $scan_schedule so the scans do not compete for disk.
  String $remote_scan_schedule = '*-*-* 05:30:00',
  # Importing hosts only: the account to push as (import-<host>).
  Optional[String] $dojo_user = undef,
  # DefectDojo host only: fill EPSS and CISA KEV on the findings (the Trivy
  # parser leaves them empty). After the 05:00 local and 05:30 remote scans, so
  # it sees the night's new findings; the 06:15 health report reads the result
  # the same morning.
  Boolean $enrich_enabled = false,
  String $enrich_schedule = '*-*-* 05:55:00',
  # SecObserve host only (trial, services/secobserve): also upload every
  # Trivy and Nuclei report there (so-import.sh), as SecObserve's local
  # superuser `importer` with the password from /opt/secobserve/.env.
  # Unset = off. A failed upload is logged and
  # never fails the DefectDojo import.
  Optional[String] $secobserve_url = undef,
  # SecObserve host only: the hosts whose scans land in SecObserve, with a
  # description for their product group ("<host> host"). Each catalog entry
  # on these hosts becomes a product in that group (so-provision.sh), plus
  # <host>-system for images without a compose project and host packages.
  Hash[String, String] $secobserve_hosts = {},
  # Importing hosts only: the SecObserve account to push as (import-<host>,
  # created on nuc by so-importers.sh from $importers), password from
  # vault_secobserve_import_password. Unset on nuc, which uses `importer`.
  Optional[String] $secobserve_user = undef,
) {
  $dir = '/usr/local/libexec/vuln-scan'
  $etc_dir = '/etc/vuln-scan'
  $so_password_file = "${etc_dir}/so-password"
  $so_login_env = $secobserve_user ? {
    undef   => '',
    default => "Environment=SO_USER=${secobserve_user}\nEnvironment=SO_PASSWORD_FILE=${so_password_file}\n",
  }
  $so_env = $secobserve_url ? {
    undef   => '',
    default => "Environment=SO_URL=${secobserve_url}\n${so_login_env}",
  }

  # Every enabled catalog entry with a domain is publicly routed through
  # mljr's Caddy (wildcard DNS), so this is the list of what the internet
  # can reach. Derived, not hardcoded: a new service is scanned from its
  # first deploy.
  $catalog_domains = flatten(lookup('services_catalog').filter |$svc| {
    pick($svc['enabled'], true) and $svc['domain'] != undef
  }.map |$svc| { $svc['domain'] })
  $nuclei_targets = $catalog_domains.unique.sort.map |$domain| { "https://${domain}" }

  file { $dir:
    ensure  => directory,
    owner   => 'root',
    group   => 'root',
    mode    => '0755',
    recurse => remote,
    purge   => true,
    source  => 'puppet:///modules/roles/vuln_scan',
  }

  $password_file = "${etc_dir}/dojo-password"

  if $dojo_user or !$importers.empty or $secobserve_url {
    file { $etc_dir:
      ensure => directory,
      owner  => 'root',
      group  => 'root',
      mode   => '0700',
    }
  }

  # Importing host: the account's password, read by dd-import.sh.
  if $dojo_user {
    $login_env = "Environment=DOJO_USER=${dojo_user}\nEnvironment=DOJO_PASSWORD_FILE=${password_file}\n"
    $login_require = File[$password_file]
    file { $password_file:
      ensure  => file,
      owner   => 'root',
      group   => 'root',
      mode    => '0600',
      content => Sensitive(lookup('vault_dojo_import_password')),
      require => File[$etc_dir],
    }
  } else {
    $login_env = ''
    $login_require = []
  }

  if $secobserve_user {
    file { $so_password_file:
      ensure  => file,
      owner   => 'root',
      group   => 'root',
      mode    => '0600',
      content => Sensitive(lookup('vault_secobserve_import_password')),
      require => File[$etc_dir],
    }
  }

  # DefectDojo host: provision the importer accounts. The credentials file
  # and the exec are two halves of one change, hence the shared guard.
  unless $importers.empty {
    $importers_file = "${etc_dir}/importers"
    $importer_lines = $importers.map |$name| {
      "${name}:${lookup("vault_dojo_import_${name}_password")}"
    }
    file { $importers_file:
      ensure  => file,
      owner   => 'root',
      group   => 'root',
      mode    => '0600',
      content => Sensitive("${importer_lines.join("\n")}\n"),
      require => File[$etc_dir],
    }

    # Through bash with a readability test: on the first rollout the scripts
    # do not exist yet during --noop, and Puppet errors on a missing command
    # or an exit 127. A plain exit 1 reads as "would run".
    exec { 'dojo-importer-provision':
      command     => "/usr/bin/bash ${dir}/dojo-importer-apply.sh",
      unless      => "/usr/bin/bash -c 'test -r ${dir}/dojo-importer-check.sh && exec bash ${dir}/dojo-importer-check.sh'",
      path        => ['/usr/bin', '/bin'],
      environment => ["DOJO_URL=${dojo_url}", "IMPORTERS_FILE=${importers_file}"],
      # The healthcheck passes before uwsgi answers the API after a
      # recreate (any .env or compose change): the token request failed
      # in that window (2026-11-20, twice). Idempotent, so retry.
      tries       => 10,
      try_sleep   => 30,
      require     => [File[$dir], File[$importers_file], Exec['services-defectdojo-healthcheck']],
    }
  }

  # SecObserve's product groups and products, from hiera and the catalog
  # (so-provision.sh). Same exec pattern as the DefectDojo importers.
  if $secobserve_url and !$secobserve_hosts.empty {
    $so_catalog = lookup('services_catalog').filter |$svc| {
      pick($svc['enabled'], true) and pick($svc['managed'], true) and $svc['host'] in $secobserve_hosts
    }
    $so_groups = Hash($secobserve_hosts.map |$host, $desc| { ["${host} host", $desc] }) + (
      $nuclei_enabled ? {
        true    => { 'external' => 'The outside view: Nuclei scans of every public hostname in the services catalog, from nuc\'s internet connection.' },
        default => {},
      }
    )
    $so_service_products = Hash($so_catalog.map |$svc| {
      $url = $svc['domain'] ? {
        undef   => '',
        default => "\n\nhttps://${svc['domain']}",
      }
      [$svc['name'], {
        'group'       => "${svc['host']} host",
        'description' => "${pick($svc['description'], $svc['name'])} (services/${svc['name']} on ${svc['host']})${url}",
      }]
    })
    $so_system_products = Hash($secobserve_hosts.keys.map |$host| {
      ["${host}-system", {
        'group'       => "${host} host",
        'description' => "${host}: host OS packages and containers without a compose project.",
      }]
    })
    $so_nuclei_product = $nuclei_enabled ? {
      true    => { $nuclei_product => {
        'group'       => 'external',
        'description' => 'Nuclei findings on the public hostnames (nuclei-scan.sh, one report per night).',
      } },
      default => {},
    }
    $so_wanted = "${etc_dir}/secobserve-products.json"
    file { $so_wanted:
      ensure  => file,
      owner   => 'root',
      group   => 'root',
      mode    => '0600',
      content => stdlib::to_json_pretty({
        'groups'   => $so_groups,
        'products' => $so_service_products + $so_system_products + $so_nuclei_product,
      }),
      require => File[$etc_dir],
    }
    # Through bash with a readability test, like dojo-importer-provision.
    exec { 'secobserve-provision':
      command     => "/usr/bin/bash ${dir}/so-provision.sh apply ${so_wanted}",
      unless      => "/usr/bin/bash -c 'test -r ${dir}/so-provision.sh && exec bash ${dir}/so-provision.sh check ${so_wanted}'",
      path        => ['/usr/bin', '/bin'],
      environment => ["SO_URL=${secobserve_url}"],
      # The backend answers a few seconds after its healthcheck turns green.
      tries       => 5,
      try_sleep   => 30,
      require     => [File[$dir], File[$so_wanted], Exec['services-secobserve-healthcheck']],
    }

    # The remote hosts' accounts (so-importers.sh), after their groups exist.
    unless $importers.empty {
      $so_importers_file = "${etc_dir}/so-importers"
      $so_importer_lines = $importers.map |$name| {
        "${name}:${lookup("vault_secobserve_import_${name}_password")}"
      }
      file { $so_importers_file:
        ensure  => file,
        owner   => 'root',
        group   => 'root',
        mode    => '0600',
        content => Sensitive("${so_importer_lines.join("\n")}\n"),
        require => File[$etc_dir],
      }
      exec { 'secobserve-importers':
        command     => "/usr/bin/bash ${dir}/so-importers.sh apply",
        unless      => "/usr/bin/bash -c 'test -r ${dir}/so-importers.sh && exec bash ${dir}/so-importers.sh check'",
        path        => ['/usr/bin', '/bin'],
        environment => ["IMPORTERS_FILE=${so_importers_file}"],
        tries       => 5,
        try_sleep   => 30,
        require     => [File[$so_importers_file], Exec['secobserve-provision']],
      }
    }
  }

  file { '/etc/systemd/system/trivy-scan.service':
    ensure  => file,
    mode    => '0644',
    content => "[Unit]\nDescription=Trivy scan of ${product} (images + host packages) into DefectDojo\nAfter=docker.service network-online.target\nWants=network-online.target\n\n[Service]\nType=oneshot\nEnvironment=TRIVY_IMAGE=${trivy_image}\nEnvironment=\"DOJO_PRODUCT=${product}\"\nEnvironment=DOJO_URL=${dojo_url}\n${login_env}${so_env}ExecStart=${dir}/trivy-scan.sh\nTimeoutStartSec=3h\nNice=19\nIOSchedulingClass=idle\nStandardOutput=journal\nStandardError=journal\n",
    require => [File[$dir], $login_require],
  }

  if $nuclei_enabled {
    file { "${dir}/nuclei-targets.txt":
      ensure  => file,
      owner   => 'root',
      group   => 'root',
      mode    => '0644',
      content => "${nuclei_targets.join("\n")}\n",
      require => File[$dir],
    }

    file { '/etc/systemd/system/nuclei-scan.service':
      ensure  => file,
      mode    => '0644',
      content => "[Unit]\nDescription=Nuclei scan of the public hostnames into DefectDojo\nAfter=docker.service network-online.target\nWants=network-online.target\n\n[Service]\nType=oneshot\nEnvironment=NUCLEI_IMAGE=${nuclei_image}\nEnvironment=NUCLEI_TARGETS=${dir}/nuclei-targets.txt\nEnvironment=\"DOJO_PRODUCT=${nuclei_product}\"\nEnvironment=DOJO_URL=${dojo_url}\n${so_env}ExecStart=${dir}/nuclei-scan.sh\nTimeoutStartSec=2h\nNice=19\nIOSchedulingClass=idle\nStandardOutput=journal\nStandardError=journal\n",
      require => [File[$dir], File["${dir}/nuclei-targets.txt"]],
    }

    $nuclei_on_calendar = $nuclei_schedule.map |$c| { "OnCalendar=${c}\n" }.join('')

    file { '/etc/systemd/system/nuclei-scan.timer':
      ensure  => file,
      mode    => '0644',
      content => "[Unit]\nDescription=Nightly Nuclei scan of the public hostnames\n\n[Timer]\n${nuclei_on_calendar}Persistent=true\nRandomizedDelaySec=10min\nUnit=nuclei-scan.service\n\n[Install]\nWantedBy=timers.target\n",
    }
  }

  file { '/etc/systemd/system/trivy-scan.timer':
    ensure  => file,
    mode    => '0644',
    content => "[Unit]\nDescription=Nightly Trivy scan of ${product}\n\n[Timer]\nOnCalendar=${scan_schedule}\nPersistent=true\nRandomizedDelaySec=10min\nUnit=trivy-scan.service\n\n[Install]\nWantedBy=timers.target\n",
  }

  # Remote daemons, scanned from this host with the admin login (this is the
  # DefectDojo host). TRIVY_SCAN_HOST=false: no host package scan.
  $remote_docker_scans.each |$name, $docker_host| {
    file { "/etc/systemd/system/trivy-scan-${name}.service":
      ensure  => file,
      mode    => '0644',
      content => "[Unit]\nDescription=Trivy scan of the containers on ${name} into DefectDojo\nAfter=docker.service network-online.target\nWants=network-online.target\n\n[Service]\nType=oneshot\nEnvironment=TRIVY_IMAGE=${trivy_image}\nEnvironment=\"DOJO_PRODUCT=${name}\"\nEnvironment=DOJO_URL=${dojo_url}\nEnvironment=DOCKER_HOST=${docker_host}\nEnvironment=TRIVY_SCAN_HOST=false\n${so_env}ExecStart=${dir}/trivy-scan.sh\nTimeoutStartSec=3h\nNice=19\nStandardOutput=journal\nStandardError=journal\n",
      require => File[$dir],
    }

    file { "/etc/systemd/system/trivy-scan-${name}.timer":
      ensure  => file,
      mode    => '0644',
      content => "[Unit]\nDescription=Nightly Trivy scan of the containers on ${name}\n\n[Timer]\nOnCalendar=${remote_scan_schedule}\nPersistent=true\nRandomizedDelaySec=10min\nUnit=trivy-scan-${name}.service\n\n[Install]\nWantedBy=timers.target\n",
    }

    service { "trivy-scan-${name}.timer":
      ensure    => running,
      enable    => true,
      subscribe => File["/etc/systemd/system/trivy-scan-${name}.timer"],
      require   => Exec['trivy-scan-daemon-reload'],
    }
  }

  if $enrich_enabled {
    file { '/etc/systemd/system/dd-enrich.service':
      ensure  => file,
      mode    => '0644',
      content => "[Unit]\nDescription=Fill EPSS and CISA KEV on the DefectDojo findings\nAfter=network-online.target\nWants=network-online.target\n\n[Service]\nType=oneshot\nEnvironment=DOJO_URL=${dojo_url}\nExecStart=/usr/bin/bash ${dir}/dd-enrich.sh\nTimeoutStartSec=1h\nNice=19\nStandardOutput=journal\nStandardError=journal\n",
      require => File[$dir],
    }

    file { '/etc/systemd/system/dd-enrich.timer':
      ensure  => file,
      mode    => '0644',
      content => "[Unit]\nDescription=Daily EPSS and CISA KEV enrichment of the DefectDojo findings\n\n[Timer]\nOnCalendar=${enrich_schedule}\nPersistent=true\nRandomizedDelaySec=5min\nUnit=dd-enrich.service\n\n[Install]\nWantedBy=timers.target\n",
    }
  }

  # Puppet's systemd service provider does not run `daemon-reload` on its
  # own when a unit file changes (same gotcha as roles::hawser_agent).
  $nuclei_units = $nuclei_enabled ? {
    true    => [
      File['/etc/systemd/system/nuclei-scan.service'],
      File['/etc/systemd/system/nuclei-scan.timer'],
    ],
    default => [],
  }
  $enrich_units = $enrich_enabled ? {
    true    => [
      File['/etc/systemd/system/dd-enrich.service'],
      File['/etc/systemd/system/dd-enrich.timer'],
    ],
    default => [],
  }
  $remote_units = $remote_docker_scans.keys.map |$name| {
    [
      File["/etc/systemd/system/trivy-scan-${name}.service"],
      File["/etc/systemd/system/trivy-scan-${name}.timer"],
    ]
  }.flatten
  exec { 'trivy-scan-daemon-reload':
    command     => '/usr/bin/systemctl daemon-reload',
    refreshonly => true,
    subscribe   => [
      File['/etc/systemd/system/trivy-scan.service'],
      File['/etc/systemd/system/trivy-scan.timer'],
    ] + $nuclei_units + $enrich_units + $remote_units,
  }

  service { 'trivy-scan.timer':
    ensure    => running,
    enable    => true,
    subscribe => File['/etc/systemd/system/trivy-scan.timer'],
    require   => Exec['trivy-scan-daemon-reload'],
  }

  if $enrich_enabled {
    service { 'dd-enrich.timer':
      ensure    => running,
      enable    => true,
      subscribe => File['/etc/systemd/system/dd-enrich.timer'],
      require   => Exec['trivy-scan-daemon-reload'],
    }
  }

  if $nuclei_enabled {
    service { 'nuclei-scan.timer':
      ensure    => running,
      enable    => true,
      subscribe => File['/etc/systemd/system/nuclei-scan.timer'],
      require   => Exec['trivy-scan-daemon-reload'],
    }
  }
}
