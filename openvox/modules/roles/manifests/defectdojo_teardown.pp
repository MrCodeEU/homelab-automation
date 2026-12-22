# DefectDojo is retired (2026-12-22, #810): SecObserve (services/secobserve)
# replaced it, every host's scans go there (roles::vuln_scan), and the daily
# report reads it (healthreport's secobserve collector). This removes what
# DefectDojo and its importers left on a host. Idempotent; remove the class
# once every host has applied it.
#
# Every host: the importer password file of the old dd-import.sh.
# $server (nuc): DefectDojo's containers, volumes and directory, the
# dd-enrich timer and the importer credentials. Owner decision 2026-12-22:
# one final pg_dump is kept ($archive, backed up with secobserve,
# roles::backup), the rest is deleted. The containers and volumes go only
# while that dump exists, so a host without it keeps its data. The services
# role's orphan cleanup would stop the containers but keep the volumes.
class roles::defectdojo_teardown (
  Boolean $server  = false,
  String  $archive = '/opt/backups/archive/defectdojo-final-2026-12-22.sql.gz',
) {
  file { '/etc/vuln-scan/dojo-password':
    ensure => absent,
  }

  if $server {
    file { '/etc/vuln-scan/importers':
      ensure => absent,
    }

    $units = '/etc/systemd/system/dd-enrich.service /etc/systemd/system/dd-enrich.timer'
    exec { 'dd-enrich-teardown':
      command => "/bin/sh -c 'systemctl disable --now dd-enrich.timer 2>/dev/null; rm -f ${units}; systemctl daemon-reload'",
      onlyif  => "/bin/sh -c 'for u in ${units}; do test -e \$u && exit 0; done; exit 1'",
      path    => ['/usr/bin', '/bin'],
    }

    $ps      = 'docker ps -aq --filter label=com.docker.compose.project=defectdojo'
    $volumes = 'docker volume ls -q --filter name=^defectdojo-media$ --filter name=^defectdojo-postgres-data$ --filter name=^defectdojo-valkey-data$'
    $nets    = 'docker network ls -q --filter label=com.docker.compose.project=defectdojo'
    $dir     = '/opt/defectdojo'

    exec { 'defectdojo-teardown':
      command => "/bin/sh -c 'docker rm -f \$(${ps}) 2>/dev/null; docker volume rm \$(${volumes}) 2>/dev/null; docker network rm \$(${nets}) 2>/dev/null; rm -rf ${dir}; test -z \"\$(${ps})\$(${volumes})\"'",
      onlyif  => "/bin/sh -c 'test -s ${archive} && { test -e ${dir} || test -n \"\$(${ps})\$(${volumes})\"; }'",
      path    => ['/usr/bin', '/bin', '/usr/local/bin'],
    }
  }
}
