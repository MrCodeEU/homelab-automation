# Grafana Dashboards

Dashboard JSON files are provisioned on container start and refreshed by
Grafana every 30 seconds. Each subdirectory is a Grafana folder of the same
name (`foldersFromFilesStructure`); put a new dashboard into the one that
fits:

| Folder | Dashboards |
|---|---|
| `Overview/` | Homelab Overview, Health report |
| `Infrastructure/` | Storage & Host Health, Internet speed, Ziti mesh, Network map |
| `Security/` | Homelab Security, CrowdSec, DMARC Reports |
| `Logs/` | Logs explorer, Web Traffic |
| `Home/` | Home Assistant |

Moving a file between folders keeps its `uid`, so links stay valid. The
grafana post-deploy hook reloads the provider and removed the old flat
`Homelab` folder once it was empty. The Ziti alert rules
(provisioning/alerting/) are in `Infrastructure`, next to the Ziti mesh
dashboard; the old `Zero trust` folder is removed by the same hook.

Provisioned datasources use stable UIDs:

- `prometheus`
- `loki`
- `dmarc-postgres` (dmarc-monitor's Postgres, reached over Tailscale - it
  lives in a separate Compose project on `nuc`, see
  `provisioning/datasources/datasources.yml`)

## Current Dashboards

- `homelab-overview.json`: Host, Docker, storage, network, recent logs,
  fleet-wide scrape-target status, and CI-published OpenVox apply state.
- `homelab-security.json`: CrowdSec decisions, alerts, SSH/Caddy activity, and security logs.
- `homelab-storage.json`: SMART health/temperature, systemd failed units,
  btrfs pool usage/errors, and all-mounts disk usage across the fleet.
- `homelab-homeassistant.json`: HA sensor data (temperature, humidity,
  power, energy, illuminance, CO2/VOC, data rates), battery levels sorted
  low-first, unavailable entities, and device trackers. Built for maximal
  coverage of what's currently exported - expect to prune panels that turn
  out to be noise once this has been lived with for a while.
- `homelab-logs.json` (Logs explorer): every log stream in Loki. Filters job,
  host, container (multi-select) and a regex search. Line count, error lines
  and share, volume by host and by job, error lines per container over time
  and as a table, levels of the labelled sources (Home Assistant,
  Nextcloud), and log panels for error lines and all lines. "Error" is the
  healthreport's pattern including its false-positive and scanner-noise
  exclusions (tools/internal/healthreport/collectors/loki.go), so the counts
  match `log_error_rate`; if those constants change, regenerate or edit the
  queries here too.
- `homelab-web-traffic.json`: Caddy access logs from Loki (`job="caddy"`, the
  per-site logs on mljr), the replacement for GoAccess (retired 2026-12-18):
  requests, unique client IPs, bandwidth, response times, 4xx/5xx share,
  sites, paths, 404s, 5xx, visitors, status codes, slowest paths,
  browsers/OS/user agents, external referrers and the raw request log.
  Filters: site and client IP (regex). History is Loki's retention (30 d).
- `homelab-crowdsec.json`: active ban decisions (total and by origin - CAPI's
  community blocklist vs. this box's own local detections, since those are
  very different scales), alert/bucket-overflow rate, top ban reasons.
- `homelab-dmarc.json`: DMARC pass rate, message volume by disposition, top
  sending sources and top failing sources - from dmarc-monitor's parsedmarc
  Postgres database, not Prometheus/Loki like the others.
- `homelab-speedtest.json`: hourly internet speedtest from nuc (download,
  upload, latency, jitter, failed runs) and iperf3 between nuc and
  mljr/ugreen over Ziti every 2h, written by services/speedtest-metrics
  straight into VictoriaMetrics.
- `homelab-ziti-mesh.json`: the Ziti overlay as a map (Node Graph: routers,
  client identities, services, router links with latency, open circuits),
  plus routers/links/identities online, offline identities, link latency,
  circuits by service, faults and the controller's event log. From
  services/ziti-mesh-exporter on mljr (read-only identity mesh-exporter).
  The View variable hides services or clients.
- `homelab-healthreport.json`: the health report's findings (crit, warn,
  notices with "open since"), failing collectors and history, pushed by
  services/healthreport on every run: the daily report at 06:15 and
  `--metrics-only` at 00:15, 12:15, 18:15. The email stays daily.

## NAS / Unraid

NAS metrics and logs come from `services/nas-alloy`, which writes through
nas's Ziti proxy (`services/ziti-proxy-nas`) to nuc:

- Prometheus remote write: `http://127.0.0.1:19090/api/v1/write`
- Loki push API: `http://127.0.0.1:3100/loki/api/v1/push`

Use `instance="nas"` and `host="nas"` labels so the dashboards pick it up in
the same host variable as `mljr` and `nuc`.
