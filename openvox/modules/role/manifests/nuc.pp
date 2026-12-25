# role::nuc - staging + misc services (Rocky), and the reach-over-SSH
# proxy for nas/wd_mycloud (neither has a real Puppet agent). See
# role::mljr for the general roles/profiles convention this follows.
# Per-host data: data/nodes/nuc.int.mljr.eu.yaml.
class role::nuc {
  include roles::base
  include roles::ssh_hardening
  include roles::opkssh
  include roles::tcp_notsent_lowat
  include roles::ziti_renew
  # m2m sidecar binary; installed before the sidecars start (roles::ziti_tcp_proxy)
  include roles::ziti_tcp_proxy
  Class['roles::ziti_tcp_proxy'] -> Class['roles::services']
  include roles::iperf3

  include roles::wd_mycloud_mgmt_key
  include roles::nas_mgmt_key
  # nas is managed over `ssh nas-mgmt`: key and ssh_config first
  # nas's m2m sidecars run nuc's ziti-tcp-proxy binary, copied before they deploy
  include roles::nas_ziti_tcp_proxy
  # opkssh login on nas (root@nas-ssh.ziti)
  include roles::nas_opkssh
  # Inbound firewall on nas, log mode first (Phase 7)
  include roles::nas_lan_firewall
  # Containers off the LAN (Phase 7); firewalld owns the input side here
  include roles::lan_firewall
  # Dockhand on nas -> Hawser on nuc and mljr (hosts, ports, tokens)
  include roles::dockhand_environments
  Class['roles::nas_ziti_tcp_proxy'] -> Class['roles::services_nas']
  # auto-media-sort mounts the ntfy header directory that unraid_ntfy_proxy creates.
  Class['roles::unraid_ntfy_proxy'] -> Class['roles::services_nas']
  Class['roles::nas_mgmt_key'] -> Class['roles::unraid_proxy', 'roles::unraid_backup_proxy', 'roles::unraid_ntfy_proxy', 'roles::unraid_aoostar_proxy', 'roles::canary_decoys_nas', 'roles::services_nas', 'roles::unraid_host_facts_proxy']
  include roles::wd_mycloud_proxy
  include roles::wd_mycloud_node_exporter_proxy
  include roles::wd_mycloud_ziti_proxy
  include roles::unraid_proxy
  include roles::unraid_backup_proxy
  include roles::unraid_ntfy_proxy
  include roles::unraid_aoostar_proxy
  include roles::canary_decoys
  include roles::canary_decoys_nas
  include roles::services_nas
  include roles::backup
  include roles::services
  include roles::container_reconcile
  include roles::backup_remote_key
  include roles::hawser_agent
  include roles::backup_dashboard
  include roles::healthreport
  # nuc is deployed by its agent; deploy.yml no longer pushes here in apply
  # mode (docs/DEPLOY_AGENT.md).
  class { 'roles::deploy_agent': mode => 'apply' }
  include roles::host_facts_endpoint
  # FRITZ!Box addresses for CrowdSec's home allowlist on mljr
  class { 'roles::home_ip': mode => 'serve' }
  include roles::unraid_host_facts_proxy
  include roles::grafana_alloy
  include roles::tutabridge_cli
  include roles::vuln_scan
  # DefectDojo retired 2026-12-22; drop once applied everywhere.
  include roles::defectdojo_teardown
}
