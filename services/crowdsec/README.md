# CrowdSec

CrowdSec is the primary security engine for the public ingress host `mljr`.

## Components

- `crowdsec`: Dockerized CrowdSec engine and local API.
- `crowdsec-web-ui`: Web UI exposed through Caddy.
- `crowdsec-firewall-bouncer`: Host-level nftables bouncer installed by Ansible, not by this Compose file.

## Domains

- `https://crowdsec.mljr.eu`
- `https://security.mljr.eu`

Both are protected with Authelia.

## Required Secrets

| Secret | Purpose |
|--------|---------|
| `CROWDSEC_WEB_UI_PASSWORD` | Machine password used by the web UI |
| `CROWDSEC_WEB_UI_NOTIFICATION_SECRET` | Web UI notification encryption secret |
| `CROWDSEC_FIREWALL_BOUNCER_KEY` | API key used by the host firewall bouncer |

The Docker service receives `BOUNCER_KEY_firewall=${CROWDSEC_FIREWALL_BOUNCER_KEY}`. The host bouncer role writes the same key to `/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml`.

## Log Acquisition

`acquis.yaml` currently collects:

- `/var/log/secure`
- `/var/log/caddy/*.log`

Fail2ban logs are no longer collected because fail2ban is retired.

## Local Allowlist

`parsers/s02-enrich/mljr-local-allowlist.yaml` ignores known app-specific
false positives (Nocturne auth, Nextcloud client preview and upload
checks) before decisions are created. The Tailscale network
(`100.64.0.0/10`) was listed here until the hosts left the tailnet.

The home connection is in the centralized allowlist `home` instead
(`cscli allowlists inspect home`), because its addresses change:
`home-ip sync` on mljr (`roles::home_ip`, every 5 min) fills it with the
IPv4 address and the delegated IPv6 prefix the FRITZ!Box reports to
`home-ip serve` on nuc, over the Ziti service `home-ip-nuc`. Every change
goes to ntfy `homelab-security`; healthreport raises `home_ip_mismatch`
when nuc's egress IP is not the allowlisted one and `home_ip_sync_stale`
when the sync stops.

It also keeps the Nocturne Caddy access-log exception for `nc.mljr.eu` to avoid
global bans from repeated app-auth failures, and ignores the two 404s every
Nextcloud client produces after uploads on `cloud.mljr.eu`: `GET
/index.php/core/preview` (preview not generated yet) and `HEAD
/remote.php/dav/files/` (upload target does not exist yet).

Immich: successful (2xx/304) `/api/` responses on `immich.mljr.eu` are
ignored. They need a valid session or API key, and bulk actions in the web
UI fetch dozens of assets in seconds (http-crawl-non_statics banned the
owner on 2026-12-03). Immich 4xx responses still count.

OpenCloud: 401 responses on the API paths of `files.mljr.eu` (`/graph/`,
`/ocs/`, `/dav/`, `/remote.php/`) are ignored, except password-protected public links under
`dav/public-files` and paths with dot segments. The apps send several
parallel requests with an expired access token, get 401 on each, then
refresh; two such bursts banned the Android app via http-generic-bf
(2026-12-04). Basic auth is off, so these paths only take signed OIDC
tokens and a 401 there cannot be password guessing. Logins go through the
IdP under `/signin/`, which still counts.

## Local scenarios

`scenarios/mljr-paperless-token-bf.yaml` bans password guessing on
paperless-ngx's `POST /api/token/`. `/api/*` on `paperless.mljr.eu` bypasses
Authelia for the mobile app, and a wrong password there answers 400, which
the generic 401 brute-force scenarios do not count. 5 failures in a burst,
or more than one a minute sustained, trigger it.

## Austrian IPs: alert only for low-signal scenarios

The profile `at_low_signal_alert_only` in `profiles.yaml` creates no
decision for Austrian IPs on volume or 404 scenarios that ordinary app use
trips: crawl-non_statics, probing, admin-interface and technology probing,
dos-random-uri/bypass-cache. The alert is still recorded. The generic
401/403 brute-force scenarios (crowdsecurity/http-generic-bf and the
LePresidente 401/403 variants, mljr/paperless-token-bf) ban AT for 15 min instead of 4h
(`at_bruteforce_short_ban`): long enough to slow a credential guesser,
short enough for an app retrying a stale token. Other scenarios (sensitive files,
backdoors, CVE/vpatch, traversal, sqli/xss, ssh/mail brute force) still
ban AT. A captcha would be softer than a ban, but neither bouncer supports
captcha: caddy-crowdsec-bouncer and cs-firewall-bouncer both list it as
unimplemented.

## Ban Duration

`profiles.yaml` bans both IPs and ranges for a flat 4h. A progressive
duration (`duration_expr` scaling with `GetDecisionsCount`, longer for
repeat offenders) was tried but is rejected by the installed
`crowdsecurity/crowdsec:latest` image (v1.7.8): "field duration_expr not
found in type models.Decision" - crash-looped the container live on mljr.
The expr is left commented out in `profiles.yaml` as a marker to revisit
once the image supports it.

## Hub Maintenance

The post-deploy hook runs on every deployment:

```bash
docker exec crowdsec cscli hub update
docker exec crowdsec cscli hub upgrade
```

It also converges stricter HTTP scenarios:

- `crowdsecurity/http-dos-random-uri`
- `crowdsecurity/http-dos-switching-ua`
- `crowdsecurity/http-dos-invalid-http-versions`
- `crowdsecurity/http-dos-bypass-cache`
- `crowdsecurity/http-wordpress_user-enum`
- `crowdsecurity/http-wordpress_wpconfig`
- `ltsich/http-w00tw00t`

The workflow runs weekly, so installed CrowdSec parsers, scenarios, collections, and data files are kept current through normal automation.

## Useful Commands

```bash
docker exec crowdsec cscli lapi status
docker exec crowdsec cscli machines list
docker exec crowdsec cscli bouncers list
docker exec crowdsec cscli alerts list
docker exec crowdsec cscli decisions list
systemctl status crowdsec-firewall-bouncer
tail -f /var/log/crowdsec-firewall-bouncer.log
```

If the bouncer is enabled and `CROWDSEC_FIREWALL_BOUNCER_KEY` is missing, deployment intentionally fails before host enforcement is configured.
