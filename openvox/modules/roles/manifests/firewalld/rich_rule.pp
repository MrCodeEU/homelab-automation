# Manage one runtime and persistent firewalld rich rule, e.g. a port that
# only one LAN source may reach. $rule is passed to firewall-cmd verbatim.
define roles::firewalld::rich_rule (
  Pattern[/\A[A-Za-z0-9_-]+\z/] $zone,
  Pattern[/\Arule [A-Za-z0-9 .\/="_:-]+\z/] $rule,
  Enum['present', 'absent'] $ensure = 'present',
) {
  $quoted = shell_escape($rule)
  if $ensure == 'present' {
    exec { "firewalld-rich-rule-${title}":
      command => "firewall-cmd --zone=${zone} --add-rich-rule=${quoted} && firewall-cmd --permanent --zone=${zone} --add-rich-rule=${quoted}",
      unless  => "firewall-cmd --zone=${zone} --query-rich-rule=${quoted} && firewall-cmd --permanent --zone=${zone} --query-rich-rule=${quoted}",
      path    => ['/usr/bin', '/bin'],
      require => Service['firewalld'],
    }
  } else {
    exec { "firewalld-rich-rule-${title}":
      command => "firewall-cmd --zone=${zone} --remove-rich-rule=${quoted} || true; firewall-cmd --permanent --zone=${zone} --remove-rich-rule=${quoted} || true",
      onlyif  => "firewall-cmd --zone=${zone} --query-rich-rule=${quoted} || firewall-cmd --permanent --zone=${zone} --query-rich-rule=${quoted}",
      path    => ['/usr/bin', '/bin'],
      require => Service['firewalld'],
    }
  }
}
