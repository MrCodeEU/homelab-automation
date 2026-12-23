# Builds ntfy's declarative auth settings (NTFY_AUTH_USERS, NTFY_AUTH_ACCESS,
# NTFY_AUTH_TOKENS, comma-separated) from ntfy_topic_whitelist and ntfy_users
# (openvox/data/common.yaml) plus the secrets in mljr's eyaml:
#   vault_ntfy_owner_password_hash      bcrypt hash for the user owner
#   vault_ntfy_app_password_hash        bcrypt hash shared by the app users
#   vault_ntfy_token_<user>_<label>     one tk_ token per user and label
# A client on another host reads its token from a copy of the same key in
# that host's eyaml (scripts/copy-eyaml-secret.sh --from mljr), so rotating
# a token means changing both files.
# A user or token whose secret is missing is left out, so a new entry can be
# merged before its secret exists. The values go into .env single-quoted
# (bcrypt hashes contain $), so none of them may contain a single quote.
function roles::ntfy_auth(
  Array[String] $topics,
  Hash[String, Hash] $users,
  Boolean $anonymous,
) >> Hash[String, String] {
  $owner_hash = lookup('vault_ntfy_owner_password_hash', { 'default_value' => '' })
  $app_hash   = lookup('vault_ntfy_app_password_hash', { 'default_value' => '' })

  $defined = $users.keys.filter |$name| {
    ($name ? { 'owner' => $owner_hash, default => $app_hash }) != ''
  }
  $user_entries = $defined.map |$name| {
    $hash = $name ? { 'owner' => $owner_hash, default => $app_hash }
    "${name}:${hash}:user"
  }

  # ro/wo/rw per user; read: all means every topic.
  $modes = { 'read' => 'ro', 'write' => 'wo', 'read_write' => 'rw' }
  $user_access = $defined.map |$name| {
    $modes.map |$key, $mode| {
      $list = $users[$name][$key]
      $expanded = $list ? { 'all' => $topics, undef => [], default => $list }
      $expanded.map |$t| { "${name}:${t}:${mode}" }
    }
  }.flatten
  $anonymous_access = $anonymous ? {
    true    => $topics.map |$t| { "*:${t}:rw" },
    default => [],
  }

  $token_entries = $defined.map |$name| {
    pick($users[$name]['tokens'], []).map |$label| {
      $token = lookup("vault_ntfy_token_${name}_${label}", { 'default_value' => '' })
      $token ? { '' => undef, default => "${name}:${token}:${label}" }
    }
  }.flatten.filter |$e| { $e =~ NotUndef }

  $all = $user_entries + $user_access + $anonymous_access + $token_entries
  $all.each |$e| {
    if $e =~ /[',]/ {
      fail("roles::ntfy_auth: an entry for ${e.split(':')[0]} contains a quote or comma")
    }
  }

  $result = {
    'auth_users'  => $user_entries.join(','),
    'auth_access' => ($user_access + $anonymous_access).join(','),
    'auth_tokens' => $token_entries.join(','),
  }
  $result
}
