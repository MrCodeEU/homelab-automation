# Nightly vulnerability scanning, uploaded into SecObserve (roles::services'
# `secobserve` service on nuc) for deduplication, triage and the daily
# report (healthreport's secobserve collector).
#   - Trivy (from its official, pinned container) scans every running
#     container image and the host OS packages, on every host that includes
#     this class.
#   - Nuclei (likewise) scans every public hostname in the services catalog
#     from this host's internet connection, the outside view. nuc only
#     ($nuclei_enabled), the other hosts would repeat the same scan.
#
#   - Hosts that can't run a timer of their own (Unraid) are scanned from
#     here: $remote_docker_scans maps a host name to a DOCKER_HOST
#     (ssh://...), so Trivy runs on that host's Docker daemon while the
#     script, the timer and the upload stay on this host. Containers only,
#     there is no host package scan.
#
# The scripts live under files/vuln_scan/. SecObserve is reached at
# $secobserve_url: 127.0.0.1 on nuc, elsewhere the host's Ziti proxy
# (services/ziti-proxy*, service secobserve-api). Two ways to authenticate
# (so-lib.sh):
#   - On the SecObserve host (nuc): its local superuser `importer`, password
#     from /opt/secobserve/.env, no extra secret.
#   - On every other host: $secobserve_user (import-<host>), created on nuc
#     from $importers by so-importers.sh, Maintainer of its own product group
#     only. Its password is the same value in both hosts' eyaml:
#     vault_secobserve_import_<name>_password on nuc,
#     vault_secobserve_import_password on the importing host.
#
# Parameter named $scan_schedule, not $schedule - the latter collides with
# Puppet's own `schedule` metaparameter (same gotcha as
# roles::homepage_data_sync).
class roles::vuln_scan (
  String $secobserve_url,
  # The host name in SecObserve: product group "<product> host".
  String $product       = $facts['networking']['hostname'],
  # Pin on purpose: a Trivy bump can change the report format (converted to
  # CycloneDX with `trivy convert` before the upload).
  String $trivy_image   = 'ghcr.io/aquasecurity/trivy:0.76.1',
  # After the 03:00 backups, before the 06:15 health report.
  String $scan_schedule = '*-*-* 05:00:00',
  # Pin on purpose, same reasoning as $trivy_image (the JSONL format that
  # nuclei2so.jq converts).
  String $nuclei_image  = 'docker.io/projectdiscovery/nuclei:v3.11.1',
  # SecObserve product for the Nuclei results (group "external").
  String $nuclei_product  = 'public',
  Boolean $nuclei_enabled = true,
  # The unit's limit. At 100 requests/s a run took ~90 min, so at 50/s it
  # needs ~3h. 2h (2026-12-23) and 2h45min (2026-12-24) both killed the run
  # before it finished. Since 2026-12-28 a run is half the targets at 25/s
  # (nuclei-scan.sh), again ~3h. 3h45min from 23:00 (plus the timer's up to
  # 10 min delay) still ends by 02:55, before Nextcloud AIO's 03:00 backup.
  String $nuclei_timeout = '3h45min',
  # Network-only, so it can run in the quiet window before the backups;
  # Trivy is disk-heavy and runs after them. A run (half the targets at 25
  # requests/s, nuclei-scan.sh) takes ~3h and must end before Nextcloud AIO's daily
  # backup (03:00, stops Nextcloud, so the scan saw 502s there) and must not
  # overlap the Sunday maintenance windows (nuc 01:00 reboots and would kill
  # it, mljr 01:30). Hence 23:00 Sunday-Friday, and Saturday 21:00 (ends by
  # Sunday 00:55) instead of Saturday 23:00. One OnCalendar= line per entry.
  # systemd weekday ranges do not wrap past Sunday: 'Sun..Fri' is rejected
  # and the whole line dropped, so Sunday is listed separately.
  Array[String, 1] $nuclei_schedule = ['Mon..Fri,Sun *-*-* 23:00:00', 'Sat *-*-* 21:00:00'],
  # SecObserve host only: hosts that push their scans here. Each gets an
  # account import-<name> (so-importers.sh).
  Array[String] $importers = [],
  # host name => DOCKER_HOST, e.g. { nas => 'ssh://nas-mgmt' }.
  # Use the FQDN: that is the name already in root's known_hosts.
  Hash[String, String] $remote_docker_scans = {},
  # Staggered after $scan_schedule so the scans do not compete for disk.
  String $remote_scan_schedule = '*-*-* 05:30:00',
  # SecObserve host only: the hosts whose scans land in SecObserve, with a
  # description for their product group ("<host> host"). Each catalog entry
  # on these hosts becomes a product in that group (so-provision.sh), plus
  # <host>-system for images without a compose project and host packages.
  Hash[String, String] $secobserve_hosts = {},
  # Importing hosts only: the SecObserve account to push as (import-<host>),
  # password from vault_secobserve_import_password. Unset on nuc, which uses
  # `importer`.
  Optional[String] $secobserve_user = undef,
  # SecObserve host only: product rules, name => {product, the rule's match
  # fields (regexes, matched from the start), new_status/new_severity,
  # description}. so-provision.sh creates or corrects them and applies them
  # to the product's findings; rules not listed here are left alone.
  Hash[String, Hash] $secobserve_rules = {},
) {
  $dir = '/usr/local/libexec/vuln-scan'
  $etc_dir = '/etc/vuln-scan'
  $so_password_file = "${etc_dir}/so-password"
  $so_login_env = $secobserve_user ? {
    undef   => '',
    default => "Environment=SO_USER=${secobserve_user}\nEnvironment=SO_PASSWORD_FILE=${so_password_file}\n",
  }
  $so_env = "Environment=SO_URL=${secobserve_url}\n${so_login_env}"

  # Every enabled catalog entry with a domain is publicly routed through
  # mljr's Caddy (wildcard DNS), so this is the list of what the internet
  # can reach. Derived, not hardcoded: a new service is scanned from its
  # first deploy.
  $catalog_domains = flatten(lookup('services_catalog').filter |$svc| {
    pick($svc['enabled'], true) and $svc['domain'] != undef
  }.map |$svc| { $svc['domain'] })
  $nuclei_targets = $catalog_domains.unique.sort.map |$domain| { "https://${domain}" }

  # recurse => true, not remote: with remote Puppet only walks the files in
  # the module, so purge never saw the scripts removed from it (dd-*.sh
  # stayed on every host after #852). nuclei-targets.txt is its own
  # resource below and is kept.
  file { $dir:
    ensure  => directory,
    owner   => 'root',
    group   => 'root',
    mode    => '0755',
    recurse => true,
    purge   => true,
    source  => 'puppet:///modules/roles/vuln_scan',
  }

  file { $etc_dir:
    ensure => directory,
    owner  => 'root',
    group  => 'root',
    mode   => '0700',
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

  # SecObserve's product groups and products, from hiera and the catalog
  # (so-provision.sh), on the SecObserve host.
  if !$secobserve_hosts.empty {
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
        'rules'    => $secobserve_rules,
      }),
      require => File[$etc_dir],
    }
    # Through bash with a readability test: on the first rollout the scripts
    # do not exist yet during --noop, and Puppet errors on a missing command
    # or an exit 127. A plain exit 1 reads as "would run".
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
    content => "[Unit]\nDescription=Trivy scan of ${product} (images + host packages) into SecObserve\nAfter=docker.service network-online.target\nWants=network-online.target\n\n[Service]\nType=oneshot\nEnvironment=TRIVY_IMAGE=${trivy_image}\nEnvironment=\"SCAN_HOST=${product}\"\n${so_env}ExecStart=${dir}/trivy-scan.sh\nTimeoutStartSec=3h\nNice=19\nIOSchedulingClass=idle\nStandardOutput=journal\nStandardError=journal\n",
    require => File[$dir],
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
      content => "[Unit]\nDescription=Nuclei scan of the public hostnames into SecObserve\nAfter=docker.service network-online.target\nWants=network-online.target\n\n[Service]\nType=oneshot\nEnvironment=NUCLEI_IMAGE=${nuclei_image}\nEnvironment=NUCLEI_TARGETS=${dir}/nuclei-targets.txt\nEnvironment=\"SO_PRODUCT=${nuclei_product}\"\n${so_env}ExecStart=${dir}/nuclei-scan.sh\nTimeoutStartSec=${nuclei_timeout}\nNice=19\nIOSchedulingClass=idle\nStandardOutput=journal\nStandardError=journal\n",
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

  # Remote daemons, scanned from this host with its own login (this is the
  # SecObserve host). TRIVY_SCAN_HOST=false: no host package scan.
  $remote_docker_scans.each |$name, $docker_host| {
    file { "/etc/systemd/system/trivy-scan-${name}.service":
      ensure  => file,
      mode    => '0644',
      content => "[Unit]\nDescription=Trivy scan of the containers on ${name} into SecObserve\nAfter=docker.service network-online.target\nWants=network-online.target\n\n[Service]\nType=oneshot\nEnvironment=TRIVY_IMAGE=${trivy_image}\nEnvironment=\"SCAN_HOST=${name}\"\nEnvironment=DOCKER_HOST=${docker_host}\nEnvironment=TRIVY_SCAN_HOST=false\n${so_env}ExecStart=${dir}/trivy-scan.sh\nTimeoutStartSec=3h\nNice=19\nStandardOutput=journal\nStandardError=journal\n",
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

  # Puppet's systemd service provider does not run `daemon-reload` on its
  # own when a unit file changes (same gotcha as roles::hawser_agent).
  $nuclei_units = $nuclei_enabled ? {
    true    => [
      File['/etc/systemd/system/nuclei-scan.service'],
      File['/etc/systemd/system/nuclei-scan.timer'],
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
    ] + $nuclei_units + $remote_units,
  }

  service { 'trivy-scan.timer':
    ensure    => running,
    enable    => true,
    subscribe => File['/etc/systemd/system/trivy-scan.timer'],
    require   => Exec['trivy-scan-daemon-reload'],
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
