# role::ugreen - UGreen NAS (UGOS, vendor appliance, no roles::base -
# UGOS isn't dnf-managed). See role::mljr for the general roles/profiles
# convention this follows. Per-host data:
# data/nodes/ugreen.int.mljr.eu.yaml.
class role::ugreen (
  # Set false only while recovering Ugreen's vendor-managed storage. This
  # pauses management of the SFTP write target without deleting its existing
  # data or account; restore the default before repopulating backups.
  Boolean $backup_remote_target_enabled = true,
) {
  include roles::iperf3
  include roles::ssh_hardening
  # SSH login through Authelia (C14)
  include roles::opkssh
  include roles::tcp_notsent_lowat
  include roles::ziti_renew
  # m2m sidecar binary; installed before the sidecars start (roles::ziti_tcp_proxy)
  include roles::ziti_tcp_proxy
  Class['roles::ziti_tcp_proxy'] -> Class['roles::services']
  if $backup_remote_target_enabled {
    include roles::backup_remote_target
  }
  include roles::ugreen_tailscale
  include roles::ugreen_ssh_loopback
  # Inbound firewall, log mode first (Phase 7)
  include roles::lan_firewall
  include roles::canary_decoys
  include roles::services
  include roles::host_facts_endpoint
  include roles::grafana_alloy
  include roles::vuln_scan
  # DefectDojo retired 2026-12-22; drop once applied everywhere.
  include roles::defectdojo_teardown
  # Pull deploy agent; applies (roles::deploy_agent::mode in
  # data/nodes/ugreen.int.mljr.eu.yaml), deploy.yml no longer pushes here
  # (docs/DEPLOY_AGENT.md).
  include roles::deploy_agent
}
