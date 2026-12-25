# Gives nas its ntfy token (ntfy user nas, vault_ntfy_token_nas_nas in nuc's
# eyaml) - proxy-exec from nuc, same shape as roles::unraid_backup_proxy.
#
# roles::ntfy_token_file writes the header to /etc/ntfy-tokens/nas.header on
# nuc; header-apply.sh copies it to the array (the Unraid root is tmpfs) at
# /mnt/user/appdata/homelab/ntfy/nas.header, where backup-content.sh reads it
# with curl -H @file. agent-apply.sh sets NTFY_TOKEN in Unraid's own ntfy
# notification agent from that copy, on nas itself, so the token never sits
# in a command line. The agent script is Unraid-UI-owned: the UI reads the
# value back when its settings are saved, so it survives a save from there.
# Without the eyaml key the header is empty and both steps do nothing, so
# the clients stay anonymous.
class roles::unraid_ntfy_proxy (
  String $work_dir = '/usr/local/libexec/openvox-unraid-ntfy',
) {
  roles::ntfy_token_file { 'nas':
    host => 'nas',
  }

  file { $work_dir:
    ensure  => directory,
    mode    => '0755',
    recurse => true,
    purge   => true,
    source  => 'puppet:///modules/roles/unraid_ntfy',
  }

  exec { 'unraid-ntfy-header':
    command => "${work_dir}/header-apply.sh",
    unless  => "${work_dir}/header-check.sh",
    path    => ['/usr/bin', '/bin'],
    require => [File[$work_dir], Roles::Ntfy_token_file['nas']],
  }

  exec { 'unraid-ntfy-agent':
    command => "${work_dir}/agent-apply.sh",
    unless  => "${work_dir}/agent-check.sh",
    path    => ['/usr/bin', '/bin'],
    require => Exec['unraid-ntfy-header'],
  }
}
