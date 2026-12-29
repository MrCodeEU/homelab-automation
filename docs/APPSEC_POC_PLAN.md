# CrowdSec AppSec (WAF) proof of concept

Status: PoC measured, decision GO (2026-10-25). Production rollout running, see "Rollout status". Backlog entry: "CrowdSec AppSec PoC".

## Goal

Decide with measurements, not opinions, whether CrowdSec AppSec in front of
mljr's Caddy is worth running. Nothing in production changes during the PoC.

Go only if **all** of these hold:

| # | Criterion | How it is measured |
|---|-----------|--------------------|
| 1 | No false positive on legitimate traffic after tuning | Replay of 7 days of real mljr requests against the PoC, 0 blocks and under 0.1 % alerts |
| 2 | Catches real attacks | Share of Nuclei attack requests AppSec flags, per template tag; plus the CVE virtual-patching tests |
| 3 | Fail-open works | AppSec stopped mid-test: requests still pass, Caddy logs the error |
| 4 | Large uploads are safe | 1 GiB PUT to an excluded path finishes; a 5 MiB body to an inspected path is capped, not buffered whole |
| 5 | Cheap enough for mljr | p95 added latency under 20 ms; crowdsec container memory growth under 400 MB (mljr has about 2.4 GB available of 7.6 GB) |
| 6 | Maintainable | Custom Caddy build is reproducible from a pinned commit and can be rolled back to the COPR package in one apply |

## Facts checked

- mljr runs CrowdSec **1.8.1** (container `crowdsec`), Caddy **2.11.7** from the COPR package, 46 vhost snippets in `/etc/caddy/conf.d`, one global `access` log.
- Collections installed today: base-http-scenarios, caddy, http-cve, linux, sshd, postfix, dovecot, whitelist-good-actors, mailcow, authelia. **No AppSec collections yet.**
- The only bouncer today is the nftables firewall bouncer. The Caddy bouncer is new.
- AppSec is a component inside the CrowdSec engine (acquisition `source: appsec`, listens on `127.0.0.1:7422` by default). It needs `crowdsecurity/appsec-virtual-patching` and `crowdsecurity/appsec-generic-rules`. Config: `inband_rules` block immediately, `outofband_rules` only report. `on_match` hooks can override the remediation; `pre_eval` hooks can drop rules per URI or IP. [Config reference](https://docs.crowdsec.net/docs/next/appsec/configuration), [general setup](https://docs.crowdsec.net/docs/next/appsec/quickstart/general_setup.md).
- Caddy side is [hslatman/caddy-crowdsec-bouncer](https://github.com/hslatman/caddy-crowdsec-bouncer), built with xcaddy from `.../http` and `.../appsec`. Global options: `api_url`, `api_key`, `ticker_interval`, `appsec_url`, `appsec_fail_open` (a bare flag, no argument; default **fail closed**), `appsec_max_body_bytes` (default **0 = unlimited**), `appsec_timeout` (the README's `appsec_max_timeout` does not exist in v0.14.1; checked in `crowdsec/caddyfile.go`). Per route: the `appsec` directive, placed before the final handler. Upstream README shows `@main`; we pin a commit.
- Nuclei runs from nuc and nuc's IP is in CrowdSec's allowlist (`mljr-local-allowlist.yaml`). Whether that allowlist also silences AppSec alerts is **unverified**: step C1 tests it first.

## Design

Production Caddy is not touched. A throwaway second Caddy runs next to it:

```
nuc (nuclei, replay) --tailnet--> mljr 100.100.20.1:8444  caddy-poc  --appsec--> crowdsec:7422
                                                  :8445  caddy-poc (same build, no appsec, baseline)
                                       upstream: traefik/whoami (static echo)
```

- `caddy-poc` is a container from an xcaddy build, joined to the crowdsec compose network so it reaches `crowdsec:7422` and the LAPI without a host port. Only 8444/8445 are published, on the tailnet IP.
- A dedicated bouncer key (`BOUNCER_KEY_caddy_poc`), so it can be deleted without touching the firewall bouncer.
- AppSec runs with a PoC-only config `homelab/poc-logonly`: same rules as `crowdsecurity/appsec-default`, plus an `on_match` hook that sets the remediation to `allow`. Matches still create alerts, nothing is blocked. A second config `homelab/poc-block` (default remediation `ban` → 403) is switched in for the blocking runs.
- The shared AppSec port only matters for the PoC; production Caddy does not point at it until a go decision.

## Phases

**A. Build (no host changes).**
1. Dockerfile `services/caddy-poc/Dockerfile`: `xcaddy build` pinned to the Caddy version in use and to a specific bouncer commit (recorded in the file).
2. Record image digest, binary size, SBOM/Trivy result (the nightly Trivy scan into SecObserve already covers images).

**B. Enable the component on mljr (small PR, additive).**
1. `services/crowdsec`: add `crowdsecurity/appsec-virtual-patching crowdsecurity/appsec-generic-rules` to `COLLECTIONS`, a new `appsec` block in `acquis.yaml` (`listen_addr: 0.0.0.0:7422` inside the container, no published port), mount the two appsec-config files, add `BOUNCER_KEY_caddy_poc`.
2. Check: `cscli appsec-configs list`, `curl` to the test URL from the CrowdSec docs, `cscli alerts list | grep appsec-generic-test`.
3. Compare crowdsec memory before and after (criterion 5).

**C. Measure.**
1. *Allowlist check:* one Nuclei template from nuc against 8444; confirm an AppSec alert appears despite nuc being allowlisted. If not, run the attack set from the workstation instead (and note it).
2. *Detection:* nuclei-scan against 8444 with the same severity and exclude-tags as the nightly scan, then group alerts by rule and by template id. Baseline: same run against 8445.
3. *False positives:* take 7 days of `/var/log/caddy/access.log` from mljr, rebuild request lines (method, URI, selected headers, no bodies, no auth cookies), replay at low rate against 8444 in log-only mode. Alert per 1000 requests, grouped by vhost. Each alert is read and either tuned away with a `pre_eval` rule removal (written down) or counted as a real hit.
4. *Blocking run:* switch to `poc-block`, repeat C2 and C3. Expected: attacks 403, replay unchanged.
5. *Fail-open:* `docker stop` the crowdsec container mid-replay. Requests keep passing; the Caddy error log shows the fallback.
6. *Uploads:* 1 GiB PUT to a path excluded from `appsec`; 5 MiB POST to an inspected path with `appsec_max_body_bytes 1048576`. Watch Caddy and crowdsec memory.
7. *Latency:* `hey`/`wrk` 5000 requests, 20 connections, 8444 vs 8445; compare p50/p95/p99.

**D. Decision.** Fill in the table at the top, write results into this file, then go or no-go. A no-go removes `caddy-poc`, the bouncer key and the appsec acquisition (they are all additive, so this is a revert).

## Results so far

**B (2026-10-25, deployed to mljr, PoC listeners up):**

- Chain verified from nuc over the tailnet against `100.100.20.1`: clean request 200; known phpunit RCE probe 200 in log-only mode with the rule counted; same probe with `X-Appsec-Mode: block` 403; the same probe on the baseline `:8445` 200.
- Mode switch: `homelab/poc` returns `allow` unless the request has `X-Appsec-Mode: block`. Log-only matches still raise alerts.
- Allowlist question answered: the CrowdSec allowlist (nuc's tailnet IP, the home IP) does **not** suppress AppSec alerts, so Nuclei from nuc is measurable.
- Ban risk checked in a throwaway container with mljr's real profiles: 25 blocked probes per IP produced alerts but **no ban decisions**, so a blocking run cannot get nuc banned by the firewall bouncer.
- Memory (criterion 5): crowdsec 67.5 MiB before, 84.3 MiB after (+17 MiB); caddy-poc 22 MiB; host available memory unchanged (about 2.3 GB).
- Gotchas found: the Caddy binary has the file capability `cap_net_bind_service`, so `cap_drop: ALL` needs `cap_add: NET_BIND_SERVICE`; the builder image sets its own `CADDY_VERSION` env, so the Dockerfile arg is `CADDY_TAG`; the image is built on nuc and loaded on mljr (xcaddy is too heavy to run beside production).

**C2 Nuclei detection (2026-10-25):** Nuclei v3.11.1, 6051 templates, about 14,000 requests per run against `:8444`. Log-only: 10,126 requests processed, 1,499 matched, 95 distinct rules, none blocked. Block mode: exactly the 1,499 matched requests got 403, everything else passed. 1,300 of the 1,499 are one Grafana path-traversal template; the other 198 are phpunit `eval-stdin.php`, `.env`/`.git`, WordPress plugin and misc CVE paths. The out-of-band `experimental-no-user-agent` rule fired 1,456 times and blocked nothing, as designed. The upstream is a static echo, so Nuclei findings carry no meaning and there is no recall percentage.

**C3 replay of real traffic (2026-10-25):** source = Loki, mljr Caddy logs of the last 7 days, only requests served 2xx/3xx (about 647k lines), deduplicated to 117,704 unique request shapes (method, host, URI with token-like path parts and query values masked, User-Agent, Accept, Content-Type; no cookies, no bodies). Replayed in block mode at 200 req/s over 10 min, 12 connections. mljr load average rose to about 7 on 4 CPUs, crowdsec peaked at 124 % CPU and 144 MiB, no Kuma monitor went down.

- 108,960 x 200, 3,704 x 307, 5,038 x 403, 2 other. The 403s weigh 6,271 of the real hits, about 1 % of served traffic.
- Of the 5,038 blocked shapes, 4,997 are reproducible with a one-by-one retry and all are scanner traffic that mljr answered with 2xx/3xx (the catch-all vhosts, or an auth redirect): `.env`/`.git`/cloud-credential file probes, path traversal, WordPress/PHP paths, CVE probes (Ivanti, Jira, Citrix and others), and scanner User-Agents. None is a legitimate user request.
- **41 blocked requests are plain `GET /` with ordinary browser User-Agents.** A one-by-one retry without the `Accept` header gave 200, which looked like a load-only false positive. A second full replay with the caddy-poc and crowdsec logs captured showed the cause: all 41 carry `Accept: ../../../../../../../../etc/passwd{{`, a path-traversal payload in a header. They are real attacks that AppSec caught, so the 5,038 blocks contain no false positive. The second run gave the same counts as the first (deterministic). Lesson: the retry must send the same headers as the original request.
- Side findings from the crowdsec log: AppSec logs `unable to parse url '//interactsh.com%2f..'` for malformed scanner URLs (harmless); a pre-existing `sending signal to central API ... Forbidden` error is unrelated to AppSec.

Criterion 1 is **met** for this replay: 0 blocks of legitimate traffic in 117,704 unique requests. Request bodies and cookies were left out of the replay on purpose, so they are not covered. Criterion 2 is met for the classes above. Criterion 5 memory is met; latency is still unmeasured.

**C5 fail-open (2026-10-25):** steady clean requests to `:8444` every 0.2 s while `docker stop crowdsec` ran for about 30 s. 97 of 97 clean requests during the outage returned 200 (slowest 0.13 s), and three `/.env` probes in block mode also returned 200, which is the intended fail-open behaviour. Caddy logged `appsec component unavailable ... connection refused` for each request. After `docker start crowdsec`, 312 of 312 requests returned 200; the first one took 0.94 s. Criterion 3 met. Cost of the test: crowdsec ingested no logs for about 30 s.

**C6 uploads (2026-10-25):** PUT of 5 MiB and 1 GiB to both listeners. All four returned 200 and sent the full body (1 GiB in 115 s through AppSec, 128 s through the baseline). caddy-poc peaked at 70 MiB, so the body is streamed, not buffered; only the first 1 MiB (`appsec_max_body_bytes`) goes to AppSec, so larger bodies are inspected only in that first MiB. crowdsec peaked at 248 MiB during the whole session (replay plus uploads), 180 MiB above the 67.5 MiB baseline. Criterion 4 met. The upstream here is `whoami`, not Nextcloud, so this shows that the plugin does not buffer or break large bodies, not that Nextcloud WebDAV works; the rollout keeps WebDAV and Immich uploads excluded anyway.

**C7 latency (2026-10-25):** the first two attempts (Python load generator from nuc and from mljr) were dominated by client noise and are discarded. Sequential curl on one connection from mljr, 1,500 requests per run, three rounds: p50 0.86–0.94 ms without AppSec, 2.58–3.03 ms with it, so AppSec adds about 1.8 ms. p95 and p99 are about 50 ms and 62–83 ms on both listeners (a TCP/curl artifact on this host, not caused by AppSec), so there is no measurable difference there. Criterion 5 met (limit 20 ms; memory 248 MiB peak against a 400 MiB growth limit).

## Decision

| # | Criterion | Result |
|---|-----------|--------|
| 1 | No false positive on legitimate traffic | Met: 0 of 117,704 real request shapes (bodies and cookies not covered) |
| 2 | Catches real attacks | Met for known classes: 1,499 Nuclei requests blocked, 5,038 real scanner requests blocked; no recall figure |
| 3 | Fail-open works | Met |
| 4 | Large uploads are safe | Met (streamed, 70 MiB peak) |
| 5 | Cheap enough | Met: +1.8 ms p50, crowdsec +180 MiB peak |
| 6 | Maintainable | Build is pinned and reproducible (PR #415); rollback via the COPR package is the rollout plan, not yet exercised |

Recommendation: **go**, as a staged rollout in log-only mode first (see below). The measurements cover only GET-style traffic with headers and URIs; bodies, cookies and real application flows (Authelia login, Mailcow SOGo/ActiveSync, Nextcloud WebDAV) are only tested by the log-only week in production, which is why blocking is not switched on at once. The decision is the user's.

## Rollout status (2026-10-25)

Live on mljr, log-only, on ten hobby vhosts (ui-showcase, regex, cron, codec, weather-cli, speedtest, wordwiz, sudoku, gameoflife, cglab). Everything is additive and reversible.

| Piece | Where |
|-------|-------|
| Release build of Caddy + CrowdSec bouncer + AppSec | `.github/workflows/caddy-build.yml` (#419): weekly and on change of `services/caddy-poc/Dockerfile`; release asset plus SHA-256 |
| Install on mljr | `roles::caddy::custom_build { tag, sha256 }` in `openvox/data/nodes/mljr...yaml` (#421). Rollback: delete the key and apply; the COPR rpm stays installed |
| AppSec in Caddy | `roles::caddy::appsec_enabled` (#422, #423): global `crowdsec {}` block, fail-open, 2 s timeout, 1 MiB body cap; per catalog entry `appsec: log\|block` and optional `appsec_exclude_paths`. The mode header `X-Appsec-Mode` is always set or stripped by Caddy |
| Alerts do not ban | `services/crowdsec/profiles.yaml` profile `appsec_alert_only` (#426) |
| Monitoring | healthreport collector `appsec` (#427): match volume and fail-open count |

The custom release is pinned in three places that must be bumped together: mljr's hiera, `.github/workflows/openvox-pr-check.yml` and `.github/workflows/deploy.yml`.

**Correction to the PoC results.** The PoC found no ban decisions for blocked probes. In production the default CrowdSec profile did turn a log-only AppSec alert into a 4 h host-wide firewall ban of the client (found when a test request banned nuc's IPv6). The `appsec_alert_only` profile fixes that; bans from the ordinary log-based scenarios (for example `crowdsecurity/CVE-2017-9841`) are unchanged. A false positive therefore costs at most one 403. Ban policy for AppSec hits in block mode is a separate, later decision.

**Order of directives.** Caddy runs `forward_auth` and `basicauth` before `route`, so AppSec inspects requests of authenticated vhosts only after Authelia let them through. Public, unauthenticated surface is inspected first; that is the surface that matters.

**Since 2026-12-29: AppSec before the login.** The 16 Authelia vhosts in log-only (#870) saw no unauthenticated traffic in six days, while scanners sent them hundreds of `.env` and `.git` probes that only Authelia answered (302/401), without a CrowdSec ban. The global Caddyfile now sets `order request_header before basic_auth` and `order appsec after request_header`, and the vhosts use a bare `appsec` directive instead of `route { appsec }`. Checked with `caddy-crowdsec adapt` (v2.11.9): request_header, appsec, basic_auth, forward_auth, then `handle` blocks and the proxy. Wrapping the auth handler in a `route` instead would sort it after `handle` blocks and open secobserve's `handle /api/*` without a login. The Authelia vhosts get a fresh log-only week from 2026-12-29, as they see unauthenticated traffic for the first time.

Next:

1. Watch the log-only week: `cscli metrics show appsec`, alerts by rule and vhost, healthreport. Any rule that matches real traffic is tuned away with a `pre_eval` rule removal and written down here.
2. If clean, add more vhosts in log-only. **2026-12-23: 21 more in log-only:** the public homepage, status, godrive-demo, service-template and newsletter, plus the 16 Authelia-protected vhosts (meant to see their traffic before the auth redirect; it did not, see 2026-12-29 below). Still without AppSec: canarytokens (a tripwire), csp-reports and ntfy (machine clients), the app APIs (forgejo, glucava, nocturne, sure, dawarich, homeassistant), and the upload-heavy vhosts below. Before Nextcloud, Immich and Mailcow, set `appsec_exclude_paths` (WebDAV, asset upload, ActiveSync/SOGo) and test with real clients.
3. Switch vhosts to `appsec: block` one by one, starting with the ten hobby vhosts.
   **2026-12-23: the nine hobby vhosts are in block mode.** Log-only results for 2026-12-16 to 12-23 (the alert retention): 372 matches on those vhosts from 180 source IPs, none from home or an internal range. Only three rules fired, all scanner probes: `vpatch-env-access` (`/.env`), `vpatch-git-config` (`/.git/config`), and four single `/` requests matching `vpatch-CVE-2025-55182`, from Google Cloud ranges. They switched together rather than one by one because they are the same kind of small static or single-page app with the same matches.
   **2026-12-29: homepage, godrive-demo, service-template and newsletter in block mode.** Log-only results for 2026-12-23 to 12-29: godrive 246, template 86, homepage 54, newsletter 44 matches, none from home or an internal range. All scanner probes: `.env` and `.git/config`, React2Shell POSTs (`vpatch-CVE-2025-55182`, `Next-Action` header, mostly Google Cloud ranges), CVE paths, a few Symfony profiler and Laravel debug probes. status.mljr.eu is a CNAME to Hetrixtools and never reaches Caddy, so its entry has no effect. The 16 Authelia vhosts saw no unauthenticated traffic at all (see "Order of directives"): the note under step 2 was wrong.
   **2026-12-29: batch 1 of the rest in log-only:** authelia (the IdP itself), forgejo (without Git over HTTP), glucava, nocturne, sure, dawarich, homeassistant, csp-reports and ntfy. One week, then block. Batch 2 (nextcloud, immich, opencloud, mailcow) waits for `appsec_exclude_paths` and tests with real clients; canarytokens stays out on purpose (a tripwire).
4. Remove the PoC: done 2026-11-24 (catalog entry, compose file and Caddyfile.poc, bouncer key `caddy_poc`). `services/caddy-poc` stays as the build source of production Caddy; the `homelab/poc` AppSec config keeps its name.

## Rollout if go (separate plans and PRs)

1. Weekly GitHub Actions build of the custom Caddy binary from pinned versions, published with a SHA-256 checksum. Renovate tracks Caddy and the bouncer commit. Puppet installs it (like the other prebuilt tools), keeping the COPR rpm installed so rollback is flipping one hiera value.
2. Production Caddy gets the global `crowdsec { ... appsec_fail_open appsec_max_body_bytes 1048576 }` block and a snippet `appsec_protect` imported per vhost, starting with the least critical vhosts.
3. Excluded from the `appsec` directive: Nextcloud WebDAV and upload paths, Immich asset upload, Mailcow ActiveSync/SOGo if the replay shows trouble.
4. Log-only first in production for a week, then blocking vhost by vhost. Kuma and healthreport already watch every vhost, plus a new healthreport rule for AppSec alert spikes.

## Risks

- **Single edge host.** A wrong rule or a hung AppSec takes every site down: mitigated by fail-open, a 2 s `appsec_timeout` and the log-only week.
- **Custom binary lag.** A Caddy CVE needs our rebuild, not a `dnf upgrade`. Mitigated by the weekly build and Renovate; accepted by the user on 2026-09-07.
- **Memory.** mljr has about 2.4 GB available; AppSec rule sets are loaded in the crowdsec process. Measured in B3.
- **Mailcow and Authelia flows** use unusual headers and bodies; the replay covers them because it uses real logs.
- **IPv6 and HTTP/3** behaviour of the plugin was not tested upstream; we only use HTTP/1.1 and HTTP/2 in the PoC and verify HTTP/3 before rollout.

## Open questions for the user

1. Replaying real request lines against the PoC is read-only for production but copies URIs (may contain tokens in query strings). OK to scrub query strings to keys only?
2. Is a first PoC on tailnet ports 8444/8445 acceptable, or should it run on a separate hostname?

## Effort

About three small PRs (build, enable component, results) plus a measurement session. The measurement session is where most of the time goes.
