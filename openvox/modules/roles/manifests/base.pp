# System packages, Docker, and host hardening for the rocky hosts (mljr,
# nuc). Port of ansible/roles/base. Complex/stateful logic (dnf.conf
# edits, fail2ban removal, swap, ssh breakglass block, journald flush) is
# real script files under files/base/ rather than Puppet heredocs -
# roles::authelia's port found real, silent Puppet-heredoc-interpolation
# bugs ($1/$2-style bash variables colliding with Puppet's own regex
# match variables), so anything with bash positional/awk-style $N stays
# out of heredocs entirely here. Per-host values are passed to script
# files via `environment`, never embedded as text - avoids that whole bug
# class outright, not just the one instance already hit.
#
# swap/cockpit/ssh-breakglass are real per-host opt-in features
# (mljr only, matches ansible/inventory/hosts.yml's host_vars) - off by
# default here too. docker_prune and the gated reboot are similarly
# off by default, matching the Ansible role's own defaults; the reboot
# script is ported faithfully but deliberately never exercised live by
# this migration (it reboots the host it runs on).
class roles::base (
  String  $timezone              = 'Europe/Vienna',
  Optional[String] $journald_max_use = undef,
  Boolean $swap_enabled           = false,
  String  $swap_file_path         = '/swapfile',
  Integer $swap_size_mb           = 2048,
  Optional[String] $public_ip     = undef,
  Optional[Integer] $ssh_breakglass_port = undef,
  Boolean $cockpit_console_enabled = false,
  Boolean $cockpit_disabled       = false,
  String  $domain                 = 'mljr.eu',
  # Self-computed from the fact CI's weekly-maintenance run sets
  # (FACTER_openvox_weekly_maintenance=true, see .github/workflows/deploy.yml)
  # instead of being passed in by every caller - the masterless equivalent
  # of Ansible's docker_prune_enabled/reboot_if_needed extra-vars. Every
  # other trigger leaves the fact unset, so both stay off by default here
  # too, same as before this was a self-computed default.
  Boolean $docker_prune_enabled   = $facts['openvox_weekly_maintenance'] == 'true',
  Boolean $reboot_if_needed       = $facts['openvox_weekly_maintenance'] == 'true',
  Boolean $reboot_enabled         = true,
  # Exact set of the trusted zone. Empty by default: Tailscale's CGNAT
  # range (100.64.0.0/10) was the default until the hosts left the tailnet
  # (Phase 5). nuc's hiera adds its real LAN (192.168.50.0/24).
  Array[String] $trusted_zone_sources = [],
  # Rich rules in the public zone, name => rule. For a host port that only
  # one LAN source may reach (nuc: Home Assistant -> ollama-lan).
  Hash[String, String] $public_rich_rules = {},
) {
  $work_dir = '/usr/local/libexec/openvox-base'

  file { $work_dir:
    ensure  => directory,
    mode    => '0755',
    recurse => true,
    purge   => true,
    source  => 'puppet:///modules/roles/base',
  }

  Exec {
    path    => ['/usr/bin', '/bin', '/usr/sbin', '/sbin'],
    require => File[$work_dir],
  }

  # ==========================================================================
  # System packages
  # ==========================================================================

  exec { 'base-timezone':
    command     => "${work_dir}/timezone-apply.sh",
    unless      => "${work_dir}/timezone-check.sh",
    environment => ["TZ_VALUE=${timezone}"],
  }

  exec { 'base-dnf-conf':
    command => "${work_dir}/dnf-conf-apply.sh",
    unless  => "${work_dir}/dnf-conf-check.sh",
  }

  exec { 'base-dnf-upgrade':
    command => "${work_dir}/dnf-upgrade-apply.sh",
    timeout => 1800,
    require => [File[$work_dir], Exec['base-dnf-conf']],
  }

  package { [
    'acl', 'git', 'curl', 'wget', 'vim', 'htop', 'net-tools',
    'ca-certificates', 'unzip', 'jq', 'tar', 'lsof', 'python3',
    'python3-pip', 'yum-utils',
  ]:
    ensure  => installed,
    require => Exec['base-dnf-upgrade'],
  }

  # ==========================================================================
  # Retired: fail2ban (superseded by CrowdSec)
  # ==========================================================================

  exec { 'base-fail2ban-remove':
    command => "${work_dir}/fail2ban-remove-apply.sh",
    unless  => "${work_dir}/fail2ban-remove-check.sh",
  }

  # ==========================================================================
  # Swapfile (optional per host)
  # ==========================================================================

  if $swap_enabled {
    exec { 'base-swap':
      command     => "${work_dir}/swap-apply.sh",
      unless      => "${work_dir}/swap-check.sh",
      environment => ["SWAP_PATH=${swap_file_path}", "SWAP_SIZE_MB=${swap_size_mb}"],
    }
  }

  # ==========================================================================
  # Docker installation
  #
  # Repo, package, and service are all owned by puppetlabs-docker (already
  # `puppet module install`-ed by scripts/install-openvox.sh, just never
  # wired in until now) - its RedHat defaults already point at
  # download.docker.com/linux/rhel, same repo the old hand-rolled
  # yum-config-manager exec targeted. buildx/compose-plugin aren't part of
  # the module's own dependent_packages list, so they stay a plain
  # package{} requiring Class['docker'].
  #
  # python3-docker (previously installed here) is gone: it existed only so
  # Ansible's community.docker modules had a Python client to shell out to.
  # Ansible is retired, nothing in this repo imports it anymore.
  # ==========================================================================

  include docker

  package { ['docker-buildx-plugin', 'docker-compose-plugin']:
    ensure  => installed,
    require => Class['docker'],
  }

  # Removes the boot-order guard that held dockerd until tailscale0 had the
  # host's tailnet IP (nothing publishes a port there any more). Drop this
  # cleanup once applied on mljr and nuc.
  file { '/etc/systemd/system/docker.service.d/10-wait-tailscale.conf':
    ensure => absent,
    notify => Exec['base-docker-dropin-reload'],
  }

  exec { 'base-docker-dropin-reload':
    command     => 'systemctl daemon-reload',
    provider    => shell,
    refreshonly => true,
  }

  # ==========================================================================
  # Docker Hub login (prevents 401s / anonymous rate limits)
  # ==========================================================================

  $dockerhub_user = lookup('vault_dockerhub_username', { 'default_value' => '' })
  $dockerhub_pass = Sensitive(lookup('vault_dockerhub_token', { 'default_value' => '' }))

  if $dockerhub_user != '' and $dockerhub_pass.unwrap != '' {
    docker::registry { 'https://index.docker.io/v1/':
      username => $dockerhub_user,
      password => $dockerhub_pass.unwrap,
      require  => Service['docker'],
    }
  }

  # ==========================================================================
  # Firewall
  # ==========================================================================

  include roles::firewalld

  # `sources` is an exact-set match (not additive) in puppet-firewalld,
  # so every source this zone needs has to be listed here via
  # $trusted_zone_sources, not layered on with separate resources.
  roles::firewalld::zone_sources { 'trusted':
    zone    => 'trusted',
    sources => $trusted_zone_sources,
  }

  $public_rich_rules.each |$name, $rule| {
    roles::firewalld::rich_rule { $name:
      zone => 'public',
      rule => $rule,
    }
  }

  # Ports nothing in this repo opened and nothing listens on (found in the
  # Phase 7 inventory, 2026-11-26); closed wherever they are left.
  $stale_ports = {
    'stale-public-8080'  => ['public', 8080],
    'stale-public-4859'  => ['public', 4859],
    'stale-trusted-4317' => ['trusted', 4317],
  }
  $stale_ports.each |$name, $spec| {
    roles::firewalld::port { $name:
      ensure   => absent,
      zone     => $spec[0],
      port     => $spec[1],
      protocol => 'tcp',
    }
  }

  # ==========================================================================
  # SSH deception cutover (opt-in, mljr only)
  # ==========================================================================

  if $public_ip and $ssh_breakglass_port {
    roles::firewalld::port { 'ssh-breakglass':
      ensure   => present,
      zone     => 'public',
      port     => $ssh_breakglass_port,
      protocol => 'tcp',
    }

    exec { 'base-selinux-breakglass-port':
      command     => "${work_dir}/selinux-breakglass-port-apply.sh",
      unless      => "${work_dir}/selinux-breakglass-port-check.sh",
      environment => ["BREAKGLASS_PORT=${ssh_breakglass_port}"],
    }

    # Provider cloud-init (Contabo) ships PasswordAuthentication yes and
    # PermitRootLogin yes; with the break-glass port public that is a
    # password-guessable root login. roles::ssh_hardening (included by
    # role::mljr with disable_passwords + permit_root_login set) owns
    # /etc/ssh/sshd_config.d/00-openvox-hardening.conf, which sorts before
    # 50-cloud-init.conf, together with the break-glass keys.

    # Contabo's cloud-init re-runs its bootcmd on every boot (it rewrites
    # PermitRootLogin and failed on Rocky 10, leaving the system degraded).
    # The image needs it only for first boot, which is long done, so it is
    # removed instead of just disabled. Besides that, its dependency dhcpcd
    # made Facter scan all of /proc for a running dhcpcd on every run; a process
    # exiting mid-scan raised "Facter: No such process @ io_fread -
    # /proc/<pid>/comm" and failed roughly one mljr noop/apply in three.
    # The live network profile (/etc/NetworkManager/system-connections/
    # cloud-init-eth0.nmconnection) and the NetworkManager drop-ins are not
    # owned by the package and stay; the package scriptlet only prints
    # "not removed" for them. Reinstalling the package is the way back.
    package { 'cloud-init':
      ensure => absent,
    }

    package { 'dhcpcd':
      ensure  => absent,
      require => Package['cloud-init'],
    }

    exec { 'base-ssh-breakglass':
      command     => "${work_dir}/ssh-breakglass-apply.sh",
      unless      => "${work_dir}/ssh-breakglass-check.sh",
      environment => [
        "PUBLIC_IP=${public_ip}",
        "BREAKGLASS_PORT=${ssh_breakglass_port}",
      ],
      require     => Exec['base-selinux-breakglass-port'],
    }
  }

  # ==========================================================================
  # Cockpit break-glass console (opt-in, mljr only) - loopback-only,
  # fronted by Caddy's cockpit.<domain> vhost (Authelia-gated).
  # ==========================================================================

  if $cockpit_console_enabled {
    file { '/etc/systemd/system/cockpit.socket.d':
      ensure => directory,
      mode   => '0755',
    }

    file { '/etc/systemd/system/cockpit.socket.d/override.conf':
      ensure  => file,
      mode    => '0644',
      content => "[Socket]\nListenStream=\nListenStream=127.0.0.1:9090\n",
      require => File['/etc/systemd/system/cockpit.socket.d'],
      notify  => Exec['base-cockpit-reload'],
    }

    file { '/etc/cockpit/cockpit.conf':
      ensure  => file,
      mode    => '0644',
      content => "[WebService]\nOrigins = https://cockpit.${domain} wss://cockpit.${domain}\nProtocolHeader = X-Forwarded-Proto\n",
      notify  => Exec['base-cockpit-reload'],
    }

    exec { 'base-cockpit-reload':
      command     => 'systemctl daemon-reload && systemctl restart cockpit.socket',
      provider    => shell,
      refreshonly => true,
    }

    service { 'cockpit.socket':
      ensure  => running,
      enable  => true,
      require => File['/etc/systemd/system/cockpit.socket.d/override.conf'],
    }

    roles::firewalld::service { 'cockpit-public':
      ensure  => absent,
      zone    => 'public',
      service => 'cockpit',
    }
  }

  # Hosts where the OS ships Cockpit on *:9090 and nothing uses it (nuc:
  # its nuc.mljr.eu vhost was removed 2026-11-08): stop the socket and
  # close the firewall service, so 9090 is not reachable at all.
  if $cockpit_disabled {
    if $cockpit_console_enabled {
      fail('roles::base: cockpit_console_enabled and cockpit_disabled are exclusive')
    }
    service { 'cockpit.socket':
      ensure => stopped,
      enable => false,
    }

    roles::firewalld::service { 'cockpit-public':
      ensure  => absent,
      zone    => 'public',
      service => 'cockpit',
    }
  }

  # ==========================================================================
  # Docker prune (opt-in maintenance)
  # ==========================================================================

  if $docker_prune_enabled {
    exec { 'base-docker-prune':
      command => "${work_dir}/docker-prune-apply.sh",
      timeout => 600,
      require => Service['docker'],
    }
  }

  # ==========================================================================
  # Persistent journald
  # ==========================================================================

  # $journald_max_use: SystemMaxUse= (e.g. '1G') for hosts with a small
  # root disk; unset keeps journald's default (10 % of the filesystem).
  $journald_max_line = $journald_max_use ? {
    undef   => '',
    default => "SystemMaxUse=${journald_max_use}\n",
  }

  file { '/var/log/journal':
    ensure => directory,
    owner  => 'root',
    group  => 'systemd-journal',
    mode   => '2755',
  }

  file { '/etc/systemd/journald.conf.d':
    ensure => directory,
    owner  => 'root',
    group  => 'root',
    mode   => '0755',
  }

  file { '/etc/systemd/journald.conf.d/99-persistent.conf':
    ensure  => file,
    owner   => 'root',
    group   => 'root',
    mode    => '0644',
    content => "# Managed by OpenVox (roles::base).\n# Without this, Storage=auto keeps logs in /run and a reboot erases them.\n[Journal]\nStorage=persistent\n${journald_max_line}",
    require => File['/etc/systemd/journald.conf.d'],
    notify  => Exec['base-journald-restart'],
  }

  exec { 'base-journald-restart':
    command     => "${work_dir}/journald-restart-apply.sh",
    refreshonly => true,
    require     => File['/var/log/journal'],
  }

  # ==========================================================================
  # Gated reboot (opt-in, off by default - never triggered by this
  # migration's own verification runs)
  # ==========================================================================

  # apply => 'finished' defers the actual reboot until Puppet's whole
  # transaction for this host is done, regardless of where in the catalog
  # this exec sits - a raw `shutdown -r +1` here used to fire mid-catalog
  # and take the host down before its own later Exec resources (service
  # deploys) had run, killing them with SIGHUP (2026-09-13, 2026-09-20).
  # The exec only decides IF a reboot is needed (via needs-restarting) and
  # notifies; the reboot resource decides WHEN to actually apply it.
  if $reboot_if_needed and $reboot_enabled {
    exec { 'base-reboot-if-needed':
      command => '/bin/true',
      unless  => "${work_dir}/reboot-needed-check.sh",
      path    => ['/usr/bin', '/bin'],
      notify  => Reboot['base-reboot-after-run'],
    }

    reboot { 'base-reboot-after-run':
      apply   => 'finished',
      message => 'Rebooting to activate installed kernel/library updates (OpenVox)',
    }
  }
}
