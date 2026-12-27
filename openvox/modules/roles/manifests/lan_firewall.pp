# Default-deny inbound for the hosts without firewalld (Phase 7): ugreen
# here, nas through roles::nas_lan_firewall. One chain, HOMELAB-INPUT,
# hooked into INPUT for IPv4 and IPv6 (files/lan_firewall/setup.sh); vendor
# chains (UGOS's UG_*, ts-input, Docker's) are left alone.
#
# Containers get their own section in HOMELAB-INPUT: new connections from
# docker0 and the compose bridges to this host's addresses are logged
# ("homelab-ctr: ") and, in enforce mode, rejected except
# $container_exceptions. Before this they were allowed wholesale.
#
# The second chain, HOMELAB-FORWARD in DOCKER-USER, keeps containers off
# the home LAN (IPv4): a compromised container cannot reach nas, Home
# Assistant, the router's admin page or another host. nuc, where firewalld
# owns the host side, sets input_scope 'containers': HOMELAB-INPUT then
# holds only the container section and lets everything else return to
# firewalld.
# Host-network containers (Alloy, the Ziti routers) do not pass FORWARD
# and are not affected. $egress_mode follows the same log-then-enforce
# path as $mode, with "homelab-fwd: " log lines.
#
# $mode 'log' (the start, 2026-11-26) blocks nothing: allowed traffic
# returns to INPUT unchanged, other new unicast traffic gets a
# rate-limited "homelab-in: " kernel log line in Loki. After about a week
# the logs decide which ports join the lists, then 'enforce' accepts the
# lists and drops the rest.
#
# Allowed by default: loopback, established, ICMP, DHCP, $interfaces (the
# tailnet until tailscaled is uninstalled), ssh 22 (LAN break-glass), the
# Ziti router 8442 and Syncthing (22000, 21027; the nas and ugreen sync
# over the LAN).
#
# UGOS rebuilds INPUT at boot and on firewall changes in its UI, so a
# timer reloads the chain (1 min after boot, then every 5 min) like
# roles::ugreen_ssh_loopback.
class roles::lan_firewall (
  Enum['full', 'containers'] $input_scope = 'full',
  Enum['log', 'enforce'] $mode = 'log',
  Enum['log', 'enforce'] $egress_mode = 'log',
  # Containers may open these to the LAN (proto:port, or a bare proto
  # such as icmp for any port): the Ziti proxy sidecars dial the routers'
  # 8442.
  Array[String] $egress_exceptions = ['tcp:8442'],
  Array[String] $lan_cidrs = ['192.168.50.0/24'],
  Array[Integer] $tcp_ports = [22, 8442, 22000],
  Array[Integer] $udp_ports = [22000, 21027],
  Array[String] $interfaces = ['tailscale+'],
  Array[String] $container_interfaces = ['docker0', 'br-+'],
  # Containers may open these on the host (proto:port): the Ziti proxy
  # sidecars dial their own host's router.
  Array[String] $container_exceptions = ['tcp:8442'],
  # Accepted only from a source (proto:port@cidr), e.g. SMB from the LAN
  # or Home Assistant's polling. IPv4 and IPv6 cidrs go to their family.
  Array[Pattern[/\A(tcp|udp):[0-9]+@[0-9a-f.:]+\/[0-9]+\z/]] $source_rules = [],
  String $dir = '/usr/local/libexec/openvox-lan-firewall',
) {
  file { $dir:
    ensure => directory,
    mode   => '0755',
  }

  file { "${dir}/setup.sh":
    ensure => file,
    mode   => '0755',
    source => 'puppet:///modules/roles/lan_firewall/setup.sh',
  }

  ['4', '6'].each |$family| {
    file { "${dir}/rules.v${family}":
      ensure  => file,
      mode    => '0644',
      content => epp('roles/lan_firewall/rules.epp', {
        'family'               => $family,
        'mode'                 => $mode,
        'scope'                => $input_scope,
        'tcp_ports'            => $tcp_ports,
        'udp_ports'            => $udp_ports,
        'interfaces'           => $interfaces,
        'container_interfaces' => $container_interfaces,
        'container_exceptions' => $container_exceptions,
        'source_rules'         => $source_rules,
        'class_name'           => 'roles::lan_firewall',
      }),
    }
  }

  file { "${dir}/rules.fwd.v4":
    ensure  => file,
    mode    => '0644',
    content => epp('roles/lan_firewall/forward.epp', {
      'mode'       => $egress_mode,
      'lan_cidrs'  => $lan_cidrs,
      'exceptions' => $egress_exceptions,
      'class_name' => 'roles::lan_firewall',
    }),
  }

  file { '/etc/systemd/system/homelab-lan-firewall.service':
    ensure  => file,
    mode    => '0644',
    content => @("UNIT"),
      [Unit]
      Description=Load the HOMELAB-INPUT chain (roles::lan_firewall)
      After=network-online.target netfilter-persistent.service docker.service

      [Service]
      Type=oneshot
      ExecStart=${dir}/setup.sh
      | UNIT
  }

  file { '/etc/systemd/system/homelab-lan-firewall.timer':
    ensure  => file,
    mode    => '0644',
    content => @(UNIT),
      [Unit]
      Description=Re-check HOMELAB-INPUT after boot and UGOS firewall rebuilds

      [Timer]
      OnBootSec=1min
      OnUnitActiveSec=5min

      [Install]
      WantedBy=timers.target
      | UNIT
  }

  exec { 'lan-firewall-daemon-reload':
    command     => '/usr/bin/systemctl daemon-reload',
    refreshonly => true,
    subscribe   => File['/etc/systemd/system/homelab-lan-firewall.service', '/etc/systemd/system/homelab-lan-firewall.timer'],
  }

  service { 'homelab-lan-firewall.timer':
    ensure  => running,
    enable  => true,
    require => Exec['lan-firewall-daemon-reload'],
  }

  exec { 'lan-firewall':
    command => "${dir}/setup.sh",
    unless  => "${dir}/setup.sh --check",
    path    => ['/usr/sbin', '/usr/bin', '/sbin', '/bin'],
    require => File["${dir}/setup.sh", "${dir}/rules.v4", "${dir}/rules.v6", "${dir}/rules.fwd.v4"],
  }
}
