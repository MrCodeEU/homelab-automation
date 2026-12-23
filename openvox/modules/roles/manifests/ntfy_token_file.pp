# Writes /etc/ntfy-tokens/<user>.header (root, 0600) with this host's ntfy
# token for the ntfy user <user>, for shell clients:
#
#   curl -H @/etc/ntfy-tokens/backup.header ...
#
# The token comes from vault_ntfy_token_<user>_<host> in this host's eyaml,
# a copy of the same key in mljr's eyaml, where roles::ntfy_auth declares it
# to ntfy (scripts/copy-eyaml-secret.sh --from mljr). Rotating a token means
# changing both files. Without the key the file is empty, and curl sends no
# Authorization header, so the client stays anonymous instead of failing.
#
# Declare it with ensure_resource: several classes on one host can share a
# user (backup.sh and paperless-mail-export both publish as backup on nuc).
define roles::ntfy_token_file (
  String $user = $title,
  String $host = $trusted['certname'].split('\.')[0],
) {
  $token = lookup("vault_ntfy_token_${user}_${host}", { 'default_value' => '' })
  if $token =~ /[\r\n]/ {
    fail("roles::ntfy_token_file: vault_ntfy_token_${user}_${host} contains a line break")
  }

  ensure_resource('file', '/etc/ntfy-tokens', {
    ensure => directory,
    owner  => 'root',
    group  => 'root',
    mode   => '0700',
  })

  file { "/etc/ntfy-tokens/${user}.header":
    ensure    => file,
    owner     => 'root',
    group     => 'root',
    mode      => '0600',
    content   => Sensitive($token ? { '' => '', default => "Authorization: Bearer ${token}\n" }),
    show_diff => false,
  }
}
