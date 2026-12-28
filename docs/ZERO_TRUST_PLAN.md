# Zero Trust Architecture Plan

Status: **planned, not started** (decided 2026-11-03 in a design-review
session, then reviewed again the same day for gaps and edge cases).
Supersedes the 2026-09-17 Tailscale-ACL-based scoping.

## Goal

This is a learning playground first. The concrete security goal is to
**reduce lateral movement**: every connection is authenticated and
authorized by identity, default-deny, and a compromised host or container
can reach only what its role needs.

Out of scope: hardware attestation, textbook NIST 800-207 completeness,
multi-admin workflows, new network hardware.

## Constraints

- **One architecture, delivered in gated phases.** Each phase leaves the
  fleet fully working, has a written rollback, and ends in a real
  go / change course / stop decision.
- **Tailscale stays in parallel until the final gate**, and most likely
  stays afterwards as the remote break-glass path (see
  [Break-glass](#break-glass)).
- **Language:** everything we write ourselves is Go. Third-party Ruby
  (OpenVox, OpenBolt) is acceptable. No Python.
- **DR target:** rebuild any host from a fresh OS install using only the git
  repo, the host's secrets key, backups, and a laptop. Every component must
  pass a drill of this.
- **Judged on** implementation effort and the security/usability tradeoff,
  measured against the Phase 0 baseline.

## Target architecture

| Concern | Decision |
|---|---|
| Overlay (machine + admin plane) | **OpenZiti**: SSH, exporters, backups, config management, service-to-service. Dark services, no inbound ports at home. |
| Web apps (human, browser) | Stay on **Caddy + OIDC** at the reverse proxy. No Ziti client needed for browsers, phones or family members. |
| Ziti controller | **mljr** (only publicly reachable host), plus a public edge router. **nuc** runs a private edge router (dials out). Always addressed by a stable DNS name (`ctrl.ziti.mljr.eu`), never by IP, because routers cache the controller's advertise address. No HA cluster: quorum needs 3 nodes, and HA v2.0.4+ has a known deadlock bug ([openziti/ziti#4542](https://github.com/openziti/ziti/issues/4542)). |
| Ziti PKI | **Root CA offline** (YubiKey or Bitwarden). Only an intermediate signing CA lives on mljr. |
| Ziti policy | **Policy as code** generated from `services_catalog`, tag-based, default-deny. Applied with **OpenTofu** and a Ziti provider (native state encryption, key in Bitwarden). Fallback is a small Go reconciler on the management API. Replaces the open "Tailscale ACL as code" backlog item. |
| Ziti identities | **Disposable.** On rebuild, re-enrol instead of restoring identity files, so they never need backing up. Cert expiry is monitored. |
| Hostnames / certnames | Move OpenVox certnames, eyaml key paths, node blocks and hiera data off `*.tail33930.ts.net` to **`<host>.int.mljr.eu`**, while Tailscale still works as a safety net. `int.mljr.eu` is **identity-only**: no public DNS records (no leak of internal names, fail-closed). It becomes the Ziti intercept domain later; short names like `ssh root@mljr` then come from a client search domain `int.mljr.eu` plus a wildcard intercept `*.int.mljr.eu`, not from per-host SSH aliases. |
| SSH auth | **Login through the IdP, no per-device keys** (decision 2026-11-07, replaces "plain OpenSSH keys in git"). **opkssh** (OpenPubkey SSH): `opkssh login` signs in at the IdP in the browser and creates a short-lived SSH key bound to the ID token; sshd checks it with `AuthorizedKeysCommand` against the IdP's public keys and an OpenVox-managed map of login to account. A new or borrowed device needs only the IdP login, as with Tailscale SSH today. Fallback if opkssh fails its PoC: an SSH CA with an OIDC provisioner (step-ca). The YubiKey `-sk` keys stay as break-glass only. |
| Identity provider | **One IdP for everything human**: web apps (Caddy + OIDC), the Ziti network login (external JWT signer), SSH (opkssh). **Authelia stays the default**; it is public at `auth.mljr.eu` on mljr, so none of this depends on Tailscale. Zitadel is a time-boxed PoC (Phase 6) with written pass/fail criteria. The IdP becomes critical for admin access: when it is down, only break-glass gets in, so it needs the same DR care as the Ziti controller. |
| Config management | **Working hypothesis (option B):** masterless OpenVox on mljr/nuc/ugreen (unchanged), plus **OpenBolt** as the push layer for laptop bootstrap, DR rebuilds and the appliances (nas, wd_mycloud). CFEngine stays dropped: it is a pull agent of the same class as `puppet apply`. A Go-native IaC tool was searched for again and none is mature. |
| Who runs what | **Laptop:** bootstrap, Ziti enrolment, DR (OpenBolt), YubiKey. **CI** (GitHub-hosted runner): routine convergence through an ephemeral, least-privilege Ziti identity per run. Preferred mechanism: a Ziti external JWT signer trusting GitHub Actions OIDC tokens, scoped by repo and ref, so there is no enrolment step and no stored credential (unverified, PoC item). Nothing new runs permanently on hosts except the existing OpenVox agent and the Ziti tunneler. |
| Devices | Laptop gets a Ziti identity from day one. Phone is optional and later. |
| Host-level controls | firewalld default-deny inbound per host, per-stack Docker networks, restricted container egress. Late phase. |
| Home LAN | The FRITZ!Box has no VLAN support, so the home LAN stays flat (accepted risk). The guest WLAN was considered and dropped: no device fits it (owner, 2026-11-04). |
| Home Assistant | Home Assistant OS is an appliance: no tunneler install on the host. nuc's Ziti router or tunneler **hosts the Home Assistant services** (SSH, API on 8123, scrape target) and forwards them over the LAN. A Ziti tunneler packaged as a Home Assistant add-on is a possible alternative, unverified. SSH today comes from the Advanced SSH & Web Terminal add-on, reached over the Tailscale add-on's network; Tailscale SSH is not available on Home Assistant. |
| Versions | Controller, routers and tunnelers pinned via OpenVox and Renovate. Upgrade order: controller first, then routers, then tunnelers. |
| Visibility | Ziti metrics, policy denials, enrolments, new identities and break-glass use go to VictoriaMetrics and healthreport. Break-glass use and every new identity raise an alert. One "overlay down" alert suppresses the per-scrape alerts it would otherwise cause. |

### Accepted risks

Written down so they are decisions, not surprises.

1. **Compromised mljr means a compromised Ziti controller.** mljr is the most
   exposed host. Mitigations: offline root CA (only an intermediate on
   mljr), controller in its own container and user separate from the web
   stack, management API bound to localhost or Ziti only (never public),
   alert on every new identity. Residual risk: an attacker with root on mljr
   can still mint identities with the intermediate until detected.
2. **The web plane does not shrink.** Caddy on mljr still reaches every home
   web backend. Ziti narrows machine-to-machine traffic only. A compromised
   mljr keeps reach to all web backends.
3. **Flat home LAN.** Without VLANs, every device on the home LAN (Home
   Assistant devices, the Unraid and Ugreen vendor web UIs) can reach the
   servers' LAN-side ports. Real segmentation would need a managed switch or
   a second router, which is out of scope. This also covers the LAN hop
   from nuc to Home Assistant.
4. **Tailscale stays in the trust base** as the remote break-glass path for
   the home hosts, locked down by ACL to break-glass SSH only.

### Root of trust

- **Single root of trust:** Bitwarden, hosted outside the lab and protected
  by hardware keys, with an offline printed recovery copy. It holds the
  per-host eyaml private keys (already the case, see
  [DISASTER_RECOVERY.md](DISASTER_RECOVERY.md)), backup passphrases, the
  Ziti offline root CA, the OpenTofu state encryption key and the
  break-glass SSH key.
- **Two YubiKeys,** registered everywhere the first one is used: Bitwarden,
  break-glass SSH, the Ziti root CA. The second is kept off site. Losing one
  must never lose access.

### Break-glass

Independent of Ziti and the IdP, exempt from zero trust, audited and
alarmed.

| Host | Remote | On site |
|---|---|---|
| mljr | Contabo panel (console); Tailscale (break-glass ACL) | n/a |
| nuc, ugreen, nas, wd_mycloud | Tailscale (break-glass ACL only) | LAN SSH with a YubiKey `ed25519-sk` key, Bitwarden-stored key as fallback |

**SSH server check (2026-11-03/04):** nuc OpenSSH 9.9p1, ugreen 9.2p1,
nas 10.3p1, wd_mycloud OpenSSH 8.4p1 (armv7l, real `sshd` listening on
`0.0.0.0:22`). All are at least 8.2, so `-sk` keys are supported.

### DR bootstrap order (target)

1. Laptop, a YubiKey and Bitwarden available (all outside the lab).
2. If mljr failed: **rebuild mljr first** from the Contabo panel, restore
   the Ziti controller from its snapshot, repoint `ctrl.ziti.mljr.eu`.
   Restoring the controller onto nuc is a **degraded emergency mode only**:
   LAN-only, with a temporary port forward on the FRITZ!Box if outside
   clients must connect.
3. Enrol the rebuilt host with a fresh one-time Ziti JWT pushed from the
   laptop (OpenBolt). Restore its eyaml key from Bitwarden.
4. Converge with OpenVox. Restore volumes from backups.
5. If the controller itself was lost and its snapshot too, recreate all
   policy from git with OpenTofu.

Bootstrap must never depend on a service that only runs inside the lab.

## Phases

Each phase ends with a gate: review its exit criteria against the
baseline and decide go, change course, or stop. Each phase lists its
rollback.

### Phase 0: Baseline and inventory (read-only)

- Classify every service into the four auth categories:
  1. Human/browser internal (OIDC at Caddy).
  2. Human/browser public (mljr.eu).
  3. Machine-to-machine internal (Ziti).
  4. External unauthenticated inbound (CSP reports, DMARC, webhooks; stays
     CrowdSec/rate-limit defended).

  Output: `docs/ZERO_TRUST_INVENTORY.md`.
- List every place that depends on a `*.tail33930.ts.net` name (certnames,
  eyaml paths, hiera, scripts, CI, monitoring targets).
- Record the metrics baseline (see [Metrics](#metrics)), including an iperf3
  LAN baseline between nas and ugreen.
- Document today's DR dependency chain end to end.

**Rollback:** none needed (read-only).
**Gate:** the inventory is complete and no service is left unclassified.

### Phase 1: Break-glass and root of trust

- Buy and register the second YubiKey.
- Enrol `ed25519-sk` keys from both YubiKeys on every host class; store the
  fallback key in Bitwarden. Home Assistant first needs working key-based
  login in the Advanced SSH add-on (it failed in Phase 0, cause unknown). Confirm the Bitwarden recovery copy exists
  offline.
- Lock Tailscale ACLs down towards the break-glass role it will keep.
- Alert on break-glass key use (sshd log, then healthreport). _Done
  2026-12-27 (#900): Grafana Loki rule "Break-glass SSH login", never
  muted; the LAN break-glass identities alarm through ziti-notify (#901)._
- **Drill on site:** reach every home host over LAN with Tailscale stopped,
  using break-glass only; reach mljr through the Contabo panel. Never stop
  Tailscale on nas or wd_mycloud remotely.

**Rollback:** remove the added keys; revert the ACL change.
**Gate:** every host is reachable through break-glass with Tailscale off.

### Phase 2: Certname decoupling

- Introduce `<host>.int.mljr.eu` as identity names only (no DNS records,
  see the decision table).
- Rename OpenVox certnames, move eyaml key paths, node blocks and hiera
  data, one host at a time, update the Bitwarden entries.
- `scripts/openvox-sync.sh` maps each SSH target to its certname and passes
  `--certname` to `puppet apply`, so identity and transport are separate.
  The eyaml helper scripts make the same split.
- Transport references (SSH targets, CI host lists, `reverse_proxy` and
  monitoring URLs, appliance proxy scripts) stay on `*.tail33930.ts.net`:
  without DNS, `int.mljr.eu` only resolves once the Ziti tunneler exists.
  They move in Phase 4.

**Rollback:** per host, revert the commit. The on-host eyaml key dir was
copied, not moved, so the old one is still in place (Tailscale still
provides connectivity throughout).
**Gate:** `grep tail33930` finds no identity use left (node files, secrets
files, eyaml key dirs, `node` blocks, certnames). Transport uses are
expected until Phase 4.

Done 2026-11-04 (#502 nuc, #503 ugreen, #504 mljr), each verified by a
live noop and apply under the new certname.

### Phase 3: OpenZiti PoC (throwaway quality)

- Controller (own container and user) and public edge router on mljr,
  private edge router on nuc, laptop identity. Offline root CA from day
  one.
- Containers, not RPMs: the official `openziti/ziti-controller` and
  `openziti/ziti-router` images, pinned by version and digest (2.0.8 at
  the start; the `latest` tag follows the last release pushed, which was
  1.6.22), deployed like every other service. `network_mode: host`, so
  firewalld governs the Ziti ports (ports published through Docker bypass
  it) and the data path has no NAT. RPMs would work on EL10 too, but a
  `dnf upgrade` could move Ziti unexpectedly.
- Ziti gets its own public ports on mljr (for example `8441` controller,
  `8442` router edge), opened in firewalld. It does not share `443` with
  Caddy, so neither depends on the other.
- Controller as built (`services/ziti-controller/`): `8441` public for the
  router control channel, client API and OIDC; management and fabric API on
  `127.0.0.1:8440` only, reached through an SSH tunnel. Admin over
  Tailscale's IP would need that IP in the server certificate; loopback is
  stricter and needs nothing extra. Trust domain `spiffe://ziti.mljr.eu`
  from the intermediate (docs/ZITI_PKI.md). `ctrl.ziti.mljr.eu` is an
  explicit DNS record with TTL 3600 (deSEC minimum).
- Routers as built (`services/ziti-router/`, `services/ziti-router-nuc/`):
  mljr's public router (`#public`) serves edge and link on one port,
  `8442` (`router.ziti.mljr.eu`); the router multiplexes them, so no
  separate link port. nuc's router (`#lan`) is outbound only (control
  channel and link dialed to mljr), with its edge listener on
  `192.168.50.30:8442` (LAN, trusted zone). Both run the host-mode tunnel
  binding, so they host services themselves. Enrolment:
  `scripts/ziti-enroll-router.sh <mljr|nuc> [--reenroll]` hands a one-time
  token from the controller to the router over SSH; certificates (1 year)
  are renewed at every router start (`--extend`).
- One non-critical service reachable only over Ziti: nuc's Grafana Alloy
  metrics endpoint (`127.0.0.1:12345`; nuc runs no node-exporter, Alloy
  collects host metrics). The Grafana UI follows only if there is time
  left. Services and policies: `scripts/ziti-poc-objects.sh` (idempotent;
  replaced in Phase 4 by OpenTofu, `ziti/tofu/` and `scripts/ziti-tofu.sh`;
  default deny: `#admin` identities dial `#admin-services`, each service
  bound by one router identity). Shared policies come before services: a
  router whose first terminator request is rejected does not retry until
  it restarts.
- Laptop (C8): `ziti/laptop/ziti-edge-tunnel.container`, a root Quadlet
  (no layering), installed and enrolled by `scripts/ziti-laptop-tunnel.sh`
  as `laptop-mrcode` (`#admin`). Tunneler fake IPs in `198.18.0.0/16`,
  because the default `100.64.0.0/10` overlaps Tailscale. It registers
  `~.` on its link when Tailscale already has `~.`, so resolved asks both.
- Short names (C10): one `ssh` service intercepts `<host>.int.mljr.eu:22`
  for the hosts on Ziti and dials the terminator named after the hostname
  (`$dst_hostname`); each router binds under its identity name, so routers
  are named after their certname (`nuc.int.mljr.eu`). The router-embedded
  tunneler does not resolve `$tunneler_id.tag[...]`. Short names come from
  SSH canonicalization (`ziti/laptop/ssh-int-mljr-eu.conf`): `ssh root@nuc`
  tries `nuc.int.mljr.eu` first, which only resolves while the tunneler is
  up, and falls back to MagicDNS/LAN otherwise and for hosts not on Ziti.
  Resolution order next to MagicDNS: a resolved search domain does not
  work, because resolved asks every link with search domains in parallel
  (`tailscale0`, `wlan0`'s `fritz.box`, `ziti0`) and takes the first
  positive answer; Tailscale or the FRITZ!Box won. The intercept lists
  hosts instead of `*.int.mljr.eu`, since a wildcard resolves every name
  and blocks that fallback. `TXT int` stops the public `*` wildcard, so
  `*.int.mljr.eu` is NXDOMAIN publicly. Non-SSH tools use the FQDN. sshd
  over Ziti sees `127.0.0.1` and needs a key in its own list (Tailscale SSH
  needs none). Decided 2026-11-07: no everyday admin key, SSH logs in
  through the IdP with opkssh (C14).
- Visibility (C11): the controller serves Prometheus `/metrics` on its
  loopback admin listener; mljr's Alloy scrapes it (job `ziti-controller`).
  It includes the metrics every router reports (`source_id` = router id),
  which vanish while a router is offline. The controller writes an event
  log (`entityChange`, `authentication`, `router`, `circuit`, `sdk`;
  rotated at 10 MB, 3 kept) that Alloy tails into Loki (job `ziti-events`,
  label `namespace`). Grafana alert rules are provisioned from
  `services/grafana/provisioning/alerting/ziti.yml` and notify ntfy topic
  `homelab-security`: controller down, router offline, link down. The
  event alerts (enrolments, configuration changes by author, failed
  logins, services whose circuits keep failing) moved to
  `tools/cmd/ziti-notify` (`roles::ziti_notify`, 2026-11-17): it reads
  the same event log on mljr, names identities and services through the
  management API, and reports a service only when at least half of its
  circuits in 10 min failed, not every retry during a restart. Policy
  denials have no event of their own: a client is never issued a session for a service it
  may not dial, so failed logins and refused circuits stand in for them.
  Router offline and link down list the production routers and the
  nuc -> mljr link by router id (a recreated router gets a new id: update
  the rule); the first version's "seen in the last 24 h" fired for every
  deleted test router. Both stay silent while the controller is not
  scraped. Fire-tested 2026-11-07, all delivered to ntfy and resolved:
  failed circuits (dial to a temporary service on a closed port, 3
  `ROUTER_ERR_CONN_REFUSED`, alert after 53 s); nuc router stopped (router
  offline and link down after 7 min); nuc -> mljr:8442 dropped on nuc, v4
  and v6, since the link runs over IPv6 (link down after 8 min, router
  offline silent: the control channel on 8441 stayed up); controller
  stopped (controller down after 7 min, the router and link rules silent).
  (`latencyProbeInterval` in the router configs is not read by 2.0.8;
  link costs are measured anyway.)
- PKI expiry (C12): healthreport's `pki` collector reads the chains the
  controller (8441) and both routers (8442) present in a TLS handshake from
  nuc. Root and intermediate: notice from 365 days (the email's Notices
  section), warn 90 (daily ntfy high), crit 30 (urgent). Controller and
  router leaves live one year and are renewed on every start, so they skip
  the notice stage and only warn/crit. Every chain must verify against the
  root pinned in the collector (a test keeps it equal to
  `ziti/pki/root-ca.crt`); a chain that does not is a crit.
- Rocky coexistence (C9), tested 2026-11-06 on mljr and nuc, one host at a
  time: `firewall-cmd --reload`, then `systemctl restart docker`. After
  each step: both routers online, the nuc-mljr link connected, Alloy and
  sshd reachable over Ziti from the laptop, containers reach the internet,
  Docker-published ports answer (mail 587 on mljr; Grafana, Kuma and
  VictoriaMetrics on nuc), no container unhealthy. Docker 29 runs with its
  firewalld backend and restores its rules after a reload by itself. A
  Docker restart took Docker down for 17-23 s; routers reconnected inside
  the router-offline alert's 5 minutes, so no alert fired.
- Data path (C6), tested 2026-11-06 with `scripts/ziti-c6-iperf.sh`. C6
  was redefined first: nas sits on the main FRITZ!Box, nuc and ugreen on a
  mesh repeater, so reaching nas through nuc's router would cross the mesh
  twice. Rule from this: every host that can run Ziti hosts its own
  services (its own router or tunneler); nuc's router is for LAN devices
  that cannot. Results (Tailscale/direct baseline measured back to back):
  - mljr to nas (Nextcloud upload), Go tunneler on nas: 94 %, circuit
    mljr router to nas only.
  - nas to mljr (download), Go tunneler: 53 %; C tunneler: hangs after
    connect; router on nas: 64 %. Plain TCP nas to mljr over the internet
    did 194 Mbit/s, so the line was not the limit. Router metrics showed
    the cause: the 4 MB xgress window full, ~450 retransmissions/s and
    duplicate acks, because nas's TCP send buffer (Unraid: BBR, 16 MB
    `tcp_wmem` max, unlimited `tcp_notsent_lowat`) queued seconds of data,
    so xgress saw a huge RTT and retransmitted data that was not lost.
  - Router on nas plus `net.ipv4.tcp_notsent_lowat=131072` on nas: 97-99 %
    (161-187 Mbit/s). Larger or smaller xgress windows and slower
    retransmit timers alone changed nothing; the Go tunneler with the same
    sysctl reached only 61 %.
  - LAN nas to ugreen (Go proxy on nas, Go host on ugreen, through nuc's
    router): 6-19 Mbit/s against 47-64 direct before the sysctl, 68 % with
    it; the mesh baseline swings 47-102 between runs. Never through mljr.
  Consequence for Phase 4/5: nas gets a router, not a tunneler, and the
  sysctl becomes part of nas's managed config.
  Retest 2026-11-07, sysctl now permanent (`roles::unraid_proxy`):
  external with a router on nas 101 % both ways (download 179-187,
  upload 146-157 Mbit/s). LAN with a router on nas as ingress
  (`CLIENT_TUNNELER=router`, link listener on nas's LAN IP, nuc's router
  links to it, measured link costs nas-nuc 13, nas-mljr 44): 53-67 Mbit/s
  against 79-107 direct (about 65 %), and 2 of 3 runs routed nas -> mljr
  -> ugreen even after the costs were measured. Smart routing's terminator
  costs outweigh a 30-point link difference, and every policy is `#all`,
  so nothing keeps a LAN-only service off mljr. Also seen: mljr linked to
  nas's LAN listener, over Tailscale's subnet route. Phase 4/5 needs
  attribute-based service-edge-router and edge-router policies (LAN-only
  services on `#lan` routers only) and link groups, before LAN traffic can
  be trusted to stay local. Decision 2026-11-07: C6 external passes; C6
  LAN is not passed with its root cause known, and the fix moves to
  Phase 4 (attribute-based policies, link groups) and Phase 5 (router on
  nas).
- Controller DR (C2), tested 2026-11-07, runbook
  [ZITI_DR.md](ZITI_DR.md). Degraded mode: the controller restored on
  nuc, `ctrl.ziti.mljr.eu` pointed at it on nuc, the mljr controller
  stopped. nuc's router was online 8 s after the flip, and an identity
  enrolled before the backup logged in fresh and connected after 13 s
  (target 15 min). Restore onto an empty data directory on mljr: 15 s,
  routers back 9 s later, no re-enrolment anywhere. Not measured: the OS
  reinstall and OpenVox run before it (Phase 7 DR drill). Findings:
  - The backup is a cold copy of `data/pki` and `data/raft` (controller
    stopped for 452 ms). `ziti fabric db snapshot` with `ziti agent
    cluster restore-from-db` is unusable: the restored controller
    rejects its own OIDC access tokens (SDK and CLI logins
    `UNAUTHORIZED`) once its leaf certificate is re-issued, which the
    container does on every start. Keeping the old leaf
    (`ZITI_AUTO_RENEW_CERTS=false`) hides it only until the next
    restart. Seen on nuc and on mljr; worth an upstream report.
  - Docker containers in host networking keep the `/etc/hosts` copy
    made at creation, so a local DNS override must also go into each
    container's hosts file.
  - Backup since #527: the cold copy goes plain to ugreen and
    age-encrypted to pCloud (`sensitive_paths` in `roles::backup`); the
    age key is offline in Bitwarden. Decrypting the pCloud copy was
    tested 2026-11-07.
- Enrol a new host (C1), tested 2026-11-07 on ugreen with the runbook
  [ZITI_ENROLL.md](ZITI_ENROLL.md): about 14 min of work from an empty
  service directory to an online router with a connected link and an ssh
  terminator (repo 1 min, CI and merge 6 min, deploy 6 min, enrolment
  9 s), waits for approval not counted. The service check failed at
  first: UGOS's `UG_SSH_INPUT` drops port 22 from loopback, so the router
  timed out dialing `127.0.0.1:22`. Fixed with
  `roles::ugreen_ssh_loopback` (#530, loopback accept, re-added by a
  timer after boot and UGOS firewall rebuilds); then sshd answered over
  Ziti with ugreen's known host key. Passed, with the caveat that a
  host's own loopback filtering is a runbook step now.
- SSH through the IdP (C14), tested 2026-11-07 on nuc: `opkssh login`
  against Authelia (client `opkssh`, two factors), then a plain
  `ssh root@nuc` over Ziti, with no `-i` and no YubiKey; sshd logs
  `Accepted publickey ... ECDSA-CERT`. Passed with Tailscale down on the
  laptop. `roles::opkssh` maps the OIDC `sub` of the Authelia user `admin`
  to `root` (Authelia's ID token carries no email claim, and two users
  share the address anyway). Client: one binary (GitHub release for
  Linux, macOS, Windows, Android, or Homebrew) and
  `scripts/opkssh-laptop.sh`; the key lasts 24 h. Considered and not
  taken: `netfoundry/ziti-ssh` (SSH CA as a Ziti service, own client;
  v0.2.2, very young), kept as a Phase 8 option once C15 is done.
  Parallel-run finding: the tunneler puts the `~.` routing domain on
  `ziti0` only while another link (`tailscale0`) has one, and it only
  re-checks on its own events. After `tailscale down`, the stale `~.`
  sends every lookup to Ziti's DNS, which answers `REFUSED` for names it
  does not intercept: no DNS at all, the tunneler cannot even resolve
  `ctrl.ziti.mljr.eu`. After `tailscale up`, Tailscale's `~.` takes
  `*.int.mljr.eu` and the Ziti names stop resolving. Workaround while
  both run: `sudo systemctl restart ziti-edge-tunnel` after switching
  Tailscale. Without Tailscale the problem does not exist.
- Ziti login through the IdP (C15), tested 2026-11-07 on the laptop with
  Tailscale down: `ziti-edge-tunnel add -j <network JWT>` (public: only
  the controller URL and CA, from `ziti edge list network-jwts`), then
  `ext-jwt-login -p authelia`, browser login at Authelia as `admin`. The
  controller logged `authentication success` for identity `idp-admin`,
  then a circuit to `ssh`, and nuc's sshd accepted the opkssh key from
  `127.0.0.1`. Passed: a device gets on the overlay with the IdP login
  and a public file, no one-time token. Findings:
  - Enrolment with only the controller URL (`add -u ... -m cert|token`,
    the identity created at first login) does not work yet: the SDK
    fetches `/network-jwts` with the OS trust store, and the client
    API's certificate is from our private CA. Phase 4: a publicly
    trusted certificate for `ctrl.ziti.mljr.eu`'s client API (alternate
    server certificate), then a device needs nothing but the URL.
  - Until then, one identity per Authelia user (`idp-admin`, external
    id = OIDC `sub`, created by `scripts/ziti-poc-objects.sh`); every
    device of that user logs in as it.
  - The Ziti SDK sends `audience=ziti`; Authelia needs the audience on
    the client (#537), otherwise `invalid_target`.
  - `ext-jwt-login` returns the URL and exits; the login only counts once
    the browser page reports success. A token-only identity needs the
    browser login again after every tunneler restart.
  - The laptop's tunneler must load an identity directory (#536), else
    `add` refuses with "add command requires an identity-dir".
- Cost on mljr (C5), measured 2026-11-07 from cAdvisor in
  VictoriaMetrics: controller 120 MiB average (183 MiB max, 19 h before
  the C2 drill), router 51 MiB average (70 MiB max, 28 h), together
  about 171 MiB of the 400 MiB limit. CPU: router 1.7 % of one core on
  average over 28 h including the C6 iperf runs, controller 1.2 % since
  its last start (cgroup `cpu.stat`, 0.4 h including the C15 logins),
  together about 3 % of the 10 % limit. Passed. Gap: cAdvisor has not
  reported `ziti-controller` since the C2 restore recreated the container
  (2026-11-07 10:10 UTC), not even after an Alloy restart; every other
  container on mljr is reported. Open item for Phase 4 monitoring.
- No regression (C13), assessed 2026-11-07 for 2026-11-05 to 2026-11-07
  against the 7 days before. Uptime Kuma: outages outside the backup
  window (00:00 to 01:59) went from 25 to 37 down beats a day, but the
  multi-monitor clusters fell from 8 to 3 (2026-11-05 18:13 and
  2026-11-06 19:45: the C9 firewalld reload and Docker restart, both
  deliberate), and the single ones are the same Caddy `502`s as before:
  a 3 s dial timeout from mljr to a home host over Tailscale. Caddy logs
  those at about 1,400 a day before Phase 3 and 850 to 1,400 during it,
  almost all to nas (`100.100.10.2`). Tailscale was never interrupted
  except where a test switched it off on the laptop. Passed. Side
  findings, not caused by Phase 3: the nas dial timeouts themselves, and
  Caddy on mljr cannot rotate its logs (`can't rename log file ...
  permission denied`), so `actual-budget.log` has been stuck at 100 MB
  since 2026-11-06.
- WD armv7 tunneler (C7), tested 2026-11-07 on wd_mycloud (My Cloud EX2
  Ultra, ARMv7 with NEON, glibc 2.31, 1 GB RAM, BusyBox):
  `ziti-edge-tunnel-Linux_arm.zip` v1.18.7.2 (sha256 `18075d1a...`,
  dynamically linked, needs glibc 2.25 and `libz.so.1`, both present)
  runs unmodified. Enrolment took 1 s; `run-host` (no tun device needed)
  connected to all three routers and hosted node_exporter as
  `exporter.wd-mycloud.int.mljr.eu:9100`, which the laptop scraped over
  Ziti. Footprint: 7.9 MB RSS; 100 scrapes (9 MB) cost 1.2 s CPU, about
  12 ms per scrape; a scrape takes 0.17 s over Ziti against 0.10 to
  0.14 s over Tailscale. Test identity, service and files removed
  afterwards. Shapes Phase 5: wd_mycloud gets the tunneler in `run-host`
  mode from the same clamAV boot hook as Tailscale, and node_exporter
  must listen on `127.0.0.1` instead of its Tailscale address.
- GitHub Actions OIDC (C4), tested 2026-11-07 (#541): the workflow
  `.github/workflows/ziti-c4.yml` logs in to the controller with the
  job's own OIDC token, then dials `nuc-alloy` with the Go SDK
  (`ziti/c4/`). Nothing is stored in GitHub: no secret, no enrolled
  identity. The ext-jwt signer `github-actions` checks GitHub's issuer
  and keys and the audience `ziti-homelab`, and matches the identity by
  `job_workflow_ref`. Identity `ci-ziti-c4` is bound to that file on
  `main`; its auth policy `ci-github` allows only that signer, and it
  may dial only `nuc-alloy`. Run 42410917827 on `main`: authenticated
  in 2.2 s, HTTP 200 from Alloy. Run 42411014562, the same file from a
  throwaway branch: refused with `401` (`externalId ...@refs/heads/test/c4-negative`
  has no identity). Passed. The Phase 4 deploy path can use the same
  pattern, one identity per workflow, in place of the Tailscale OAuth
  client. The workflow, `ziti/c4/` and the identity were removed on
  2026-11-11 (the signer and auth policy stay).
- OpenTofu (C3), tested 2026-11-07 with `scripts/ziti-c3-tofu.sh`
  (fixture `ziti/tofu-c3/main.tf`, OpenTofu 1.13.9, `netfoundry/ziti`
  2.2.1; the 0.0.5 named in the criterion is long gone). Passed: intercept
  and host configs, a service, Bind and Dial service policies, an
  edge-router and a service-edge-router policy were created (7), updated
  (port, roles, attributes: 5 changed) and deleted (one by dropping it from
  the config, the rest by destroy), with an empty `tofu plan` after every
  apply and the controller showing each change. Importing the live `ssh`
  objects and the shared `#all` policies works
  (`plan -generate-config-out`); the generated config still needs the
  computed defaults (`config_type_id`, host `listen_options` cost 0,
  `max_connections` 65535, precedence `default`) added by hand, and it
  writes roles as `@<id>`. Phase 4 therefore uses OpenTofu, not the Go
  reconciler, with these constraints:
  - The provider skips TLS verification on every management API call
    (`internal/provider/common.go`; a configured `ca` is used only for
    the mTLS login). Run it only where the path to the controller cannot
    be intercepted: on mljr against `127.0.0.1:8440` as the test does, or
    later through a Ziti service for the management API. Never over the
    internet or a LAN.
  - Write every role list sorted. The controller returns them sorted and
    the provider compares ordered lists, so `["#c3-routers", "#c3-lan"]`
    never converged (perpetual diff).
  - The OpenTofu registry has no GPG key for the provider ("Signature
    validation was skipped"): commit `.terraform.lock.hcl` so the provider
    hashes are pinned.
- Visibility wired up: metrics, denials, enrolments, new-identity alert,
  "overlay down" alert.
- Tailscale fully unchanged.
- No time box: the PoC ends when every criterion below has a result, or
  when a must-criterion clearly fails.

Exit criteria, agreed 2026-11-05 before starting. **must** criteria block
Phase 4; the others decide tooling or shape later phases.

| # | Criterion | Pass if | Class |
|---|---|---|---|
| C1 | Enrol a new Linux host | ≤ 15 min from zero to a reachable service, following a written runbook | must |
| C2 | Controller DR | Snapshot restore onto a fresh mljr in ≤ 60 min; existing identities and routers reconnect via `ctrl.ziti.mljr.eu` without re-enrolment. Degraded mode on nuc: clients reconnect ≤ 15 min after the DNS flip | must |
| C3 | OpenTofu provider (`netfoundry/ziti`, tested 2.2.1, or community `nenkoru/ziti`) | Services, service policies and edge-router policies can be created, updated and deleted against the self-hosted controller; `tofu plan` is empty after apply | decides tooling (fail: Go reconciler) |
| C4 | GitHub Actions OIDC | A CI job dials a Ziti service through an external JWT signer, with no long-lived secret | nice-to-have (fail: CI stays on Tailscale) |
| C5 | Cost on mljr | Controller and public router together use ≤ 400 MB RAM steady and ≤ 10 % of one core on average | must |
| C6 | Data path | External: mljr to nas over Ziti, with a Ziti endpoint on nas, reaches ≥ 90 % of the Tailscale path measured back to back, on a circuit mljr router to nas with no hop through nuc. LAN: nas to ugreen over Ziti reaches ≥ 75 % of the direct path measured back to back, with no traffic through mljr. `scripts/ziti-c6-iperf.sh` | must (a hairpin is an architecture failure) |
| C7 | WD armv7 tunneler | The 32-bit binary runs on wd_mycloud and hosts one service | informational, shapes Phase 5 |
| C8 | Laptop (Fedora Atomic) | Tunneler runs without rpm-ostree layering, survives a reboot, DNS intercept works with systemd-resolved | must (a container or sysext counts) |
| C9 | Rocky coexistence | Tunneler and router survive `firewall-cmd --reload` and a Docker restart; Docker networking still works | must |
| C10 | Short names (option B) | With the tunneler up, `ssh root@nuc` goes over Ziti via the `int.mljr.eu` search domain and a wildcard intercept. With it down, `nuc.int.mljr.eu` does not resolve. Resolution order next to MagicDNS during the parallel run is documented | must |
| C11 | Visibility | Ziti metrics in VictoriaMetrics; alerts for a router or overlay going down, a new identity enrolling, and policy denials | must |
| C12 | PKI | Root CA created offline (done 2026-11-05, docs/ZITI_PKI.md), only the intermediate on mljr, re-issuing the intermediate documented. A healthreport `pki` collector reports days left for the root, the intermediate and router certificates: info ≤ 365 days (daily email), warn ≤ 90 (daily ntfy, high), crit ≤ 30 (daily ntfy, urgent) | must |
| C13 | No regression | Tailscale and every existing service unchanged throughout | must |
| C14 | SSH through the IdP (added 2026-11-07) | On nuc, `opkssh login` against Authelia, then `ssh root@nuc` over Ziti, with no key file on the laptop beyond the short-lived opkssh key. Works with Tailscale down on the laptop and with the host verifying against `auth.mljr.eu` over the public internet. A second device needs only the IdP login | must for the SSH-auth decision (fail: SSH CA with OIDC, then keys) |
| C15 | Ziti network login through the IdP (added 2026-11-07) | The laptop tunneler logs in to Ziti through Authelia (external JWT signer), and a new device gets on the overlay without a one-time enrolment token file. Logging out or token expiry takes it off the overlay | decides Phase 6 criteria (fail: enrolment files, IdP question goes to Phase 6) |

**Rollback:** remove the controller, routers and tunnelers; nothing else
depends on them yet.
**Gate:** every must-criterion passes: go to Phase 4. Otherwise stop, or
change the design and repeat the failing criteria.

**Gate result, 2026-11-07: go to Phase 4.** Every criterion has a
result. Must: C1, C2, C5, C8, C9, C10, C11, C12, C13 and C14 passed. C6
passed for the external path (mljr to nas, 101 % both ways with a router
on nas); C6 on the LAN did not (about 65 %, and traffic routed through
mljr), with the root cause known: the shared `#all` policies and missing
link groups. Accepted as a design change, not a stop: the fix is part of
Phase 4 (attribute-based policies, link groups) and Phase 5 (router on
nas), and C6 LAN is the gate for any LAN-only service on Ziti. Deciding:
C3 passed, so policy as code uses OpenTofu; C15 passed, so a device joins
the overlay through Authelia without an enrolment file. Nice-to-have and
informational: C4 passed (CI uses its OIDC token), C7 passed (armv7
tunneler on wd_mycloud). Carried into Phase 4: the controller's public
certificate for the client API (URL-only enrolment needs it, C15), the
laptop DNS gotcha while Tailscale is in parallel (C14), cAdvisor no
longer reporting the controller container (C5), and an upstream report
of the `restore-from-db` OIDC bug (C2).

### Phase 4: Ziti production for mljr, nuc, ugreen

- Policy as code from `services_catalog` (OpenTofu, or the Go reconciler
  fallback).
- Move machine-to-machine traffic (exporters, backups, healthreport facts,
  Caddy upstreams from mljr to home services) onto Ziti services, one
  service at a time.
- CI: ephemeral Ziti identity per run. If that proves hard, keep Tailscale
  for CI until the final gate.
- Move the transport references left on `*.tail33930.ts.net` after Phase 2
  (SSH targets, `OPENVOX_HOSTS` and CI host lists, `reverse_proxy` and
  monitoring URLs, appliance proxy scripts) to `<host>.int.mljr.eu` intercept
  names, together with the service that carries them. 2026-11-20: laptop
  SSH targets (Makefile, `openvox-sync.sh`, eyaml helpers, `ziti-*.sh`)
  on `root@<host>.ziti` with an opkssh key check (`scripts/opk-ready.sh`);
  ugreen's `ugreen.ziti` arrives from 127.0.0.2 for root. Left: the Caddy
  fallback, nuc to nas/wd_mycloud (Phase 5), compose allowlists and the
  homepage Tailscale widget (with Tailscale itself).
- Router placement and LAN locality (from C6): every host that can run
  Ziti hosts its own services; nuc's router serves LAN devices that cannot.
  Replace the shared `#all` edge-router and service-edge-router policies
  with attribute-based ones, so LAN-only services can use `#lan` routers
  only, and use link groups so routers link only where intended (no
  mljr-to-LAN link over Tailscale's subnet route). Gate for any LAN-only
  service on Ziti: C6 LAN (`scripts/ziti-c6-iperf.sh lan`, with
  `CLIENT_TUNNELER=router`) never routes via mljr, and reaches >= 75 % of
  the direct path or the shortfall is accepted for that service.
  Retest 2026-11-20 (nas -> ugreen, Go tunnelers): 64 % with the LAN
  routers only (`ROUTER_ROLES='#lan'`, never through mljr), 61 % with
  every router (one run of three through mljr). Direct links: nuc <->
  ugreen 940 Mbit/s both ways; to nas 220-230, from nas 76-93 even with
  4 streams and no retransmits, RTT 4.7 ms against 0.6. The FRITZ!Box
  to repeater segment is the limit, not TCP or Ziti.
  2026-11-20: link groups were already in place (nuc's link listener is
  in group `lan`, only ugreen dials `lan`, mljr dials `default` only:
  links nuc->mljr, ugreen->mljr, ugreen->nuc). Edge routers by site
  (`ziti/tofu/policies.tf`): `#at-mljr` identities (caddy-mljr, m2m-mljr,
  homepage-mljr) use `#public` only, `#at-home` ones (the nuc and ugreen
  proxies, `#spike`) `#lan` only, people's devices (`#admin`, `#admins`,
  `#mobile`) any router (#624). The shared `#all` edge-router policy
  was removed afterwards, once every identity was on its new policy. Service edge-router policy stays `#all`: no
  service is LAN-only yet.
- Catalog services publish on loopback only (2026-11-20): `BIND_ADDR` is
  `127.0.0.1` on every OpenVox host (`roles::services`), and every catalog
  Ziti service's host config dials `127.0.0.1` (the routers use host
  networking). Consumers that used nuc's Tailscale IP moved: the health
  report to loopback, Grafana to dmarc-monitor's compose network, the
  DefectDojo importers on mljr and ugreen and Kuma's DefectDojo check to
  the Ziti service `defectdojo`. Ports still published on `0.0.0.0`
  (Grafana, VictoriaMetrics, Loki and others) are Phase 7. Forgejo's
  3300 and 2222 moved to `127.0.0.1` on 2026-11-21: docker publishes
  bypass firewalld, so Git over SSH was reachable on the LAN.
- Netronome retired (2026-11-20): `services/speedtest-metrics` (hourly
  Ookla speedtest, iperf3 to mljr and ugreen over Ziti) replaced its
  speedtests, Alloy its host metrics. `roles::netronome_teardown` removed
  the server, its staging copy and the agents with their data (no export,
  owner decision); nas's agent was removed by hand (no agent there).
  The teardown class went away on 2026-11-21, once every host was clean.
- Certificate renewal (2026-11-21): identities get a one-year
  certificate at enrolment. The routers (on start) and the controller
  renew their own, the SDK identities nothing. `roles::ziti_renew`
  (`tools/cmd/ziti-renew`) runs daily on mljr, nuc and ugreen: an identity
  file with under 60 days left gets a new key and certificate through the
  client API's extension (`/current-identity/authenticators/{id}/extend`,
  then `extend-verify`; the old cert works until then, so no
  re-enrolment and no gap), then its restart command (`systemctl reload
  caddy` for caddy-mljr, `docker restart <proxy>` for the m2m sidecars).
  Router, controller server, intermediate (2029-11-04) and root
  (2036-11-02) certificates are only watched. Metrics
  `ziti_identity_cert_expiry_timestamp_seconds` and
  `ziti_identity_renew_failed`; healthreport `ziti_cert_expiring` (under
  30 days), `ziti_cert_renew_failed`, `ziti_cert_renew_stale`. Tested live
  on speedtest-nuc (`ziti-renew -renew <file>`). Not covered: the phone
  (`phone-mrcode`, expires 2027-11), re-enrolled by hand with
  `scripts/ziti-enroll-phone.sh`, and the intermediate CA.
- `deploy/*` protected (2026-11-21): ruleset "Deploy request branches",
  no deletion or force-push, admin bypass (docs/DEPLOY_AGENT.md). The
  spike leftover `deploy/spike-a` was deleted.
- HTTPS for the `*.ziti` short names: dropped (2026-11-21, owner
  decision). Ziti already encrypts every connection end to end, and the
  `.ziti` names exist to avoid `*.mljr.eu`'s HSTS. A name-constrained
  sub-CA would add TLS termination on every host and a CA to install on
  the laptop and the phone, for no gain on the overlay.
- Phone second factor (2026-11-21): Authelia as secondary ext-jwt on
  `phone-mrcode` (auth policy `phone-authelia`: cert, then an Authelia
  login). Ziti Mobile Edge for Android v0.26.0 (2026-11-18) carries the
  ziti-sdk-c fix for secondary ext-jwt (#1172); v0.24 did not work.
  WAITING: v0.26.0 is a GitHub pre-release only (Play and the latest
  stable are v0.24.x), and the owner does not sideload it. Step 1 is live
  (#637: the policy, unattached, and idp-admin gone); step 2, the phone's
  external id and `auth_policy_id`, follows once a stable v0.26+ is on
  Play. The
  controller resolves the Authelia token by `sub` to the identity's
  external id and refuses a mismatch, and external ids are unique, so
  `idp-admin` (the C15 laptop test identity, unused since the laptop runs
  `laptop-mrcode` with a certificate) was deleted and the owner's sub moved
  to the phone. No public client API certificate was needed: the app's
  login goes to Authelia (`external_auth_url`), whose certificate is
  public, and back to the SDK's loopback callback
  `http://localhost:20314/auth/callback`. The ID token lives 12 h
  (Authelia `lifespans.custom.ziti`), so the app asks for the login again
  after that.
- Link heartbeats (2026-11-21): mljr's router logged 44 closed links in
  72 h ("heartbeat not received in time, closing router link connection",
  679 "pulse failed to send heartbeat: timeout waiting to put message in
  send queue"), mostly during bulk transfers (Trivy, backups). Each close
  dropped every circuit on the link (Caddy 502 bursts). Fix: link
  `closeUnresponsiveTimeout` 1m -> 3m on all three routers and
  `net.ipv4.tcp_notsent_lowat=131072` on mljr, nuc and ugreen
  (`roles::tcp_notsent_lowat`, as on nas), so heartbeats no longer wait
  behind seconds of queued data.
- m2m sidecars on `ziti-tcp-proxy` (2026-11-21): crowdsec-nuc's LAPI
  heartbeat hung for hours. A nuc-mljr link drop removed its circuits
  ("error rerouting circuit, removing: can't route"); `ziti tunnel proxy`
  (v2.0.8, SDK flow control on) got the close for one circuit but not
  the other and kept that client connection open, and CrowdSec's LAPI
  client has no timeout. Closed upstream issue #4394 is the same family.
  `tools/cmd/ziti-tcp-proxy` (sdk-golang v1.8.2, flow control at the SDK
  default, off) replaces it in all seven sidecars: half-close is passed
  on, and a connection with no byte either way for 5 min is closed, so the
  client reconnects over a new circuit. Shipped once per host by
  `roles::ziti_tcp_proxy` into `/usr/local/libexec/ziti-tcp-proxy`,
  mounted read-only into a distroless image; a new binary restarts the
  containers labelled `homelab.ziti-tcp-proxy`.
- Tailscale still in place as a fallback.

Progress:

- 2026-11-07, policy as code (#544-#546): OpenTofu in `ziti/tofu/`, run
  on mljr by `scripts/ziti-tofu.sh plan|apply`, encrypted state in
  `/opt/ziti-controller/tofu` (key `vault_ziti_tofu_key`, copy in
  Bitwarden), part of the controller's cold backup. The 17 objects of the
  PoC were imported; the plan after import was empty. Apply only from
  `main`.
  Since 2026-11-20 mljr's deploy agent applies it after each deploy of
  mljr (docs/DEPLOY_AGENT.md); plans that delete or replace are held for
  a manual `apply`.
- 2026-11-07, services from the catalog (#547): `ziti: true` on a
  `services_catalog` entry makes `<name>.<host>.int.mljr.eu:<port>`,
  hosted by the host's router on its bind address, dialable by
  `#admin-services`.
- 2026-11-08, Caddy upstreams over Ziti (#548-#551): Caddy on mljr dials
  entries with `ziti_via_caddy: true` over Ziti, as identity `caddy-mljr`
  (`ziti/tofu/caddy.tf`, dial on `#caddy`), enrolled by
  `scripts/ziti-enroll-caddy.sh` into `/etc/caddy/ziti/caddy-mljr.json`.
  The transport is the ziti-caddy plugin, kept in
  `services/caddy-poc/ziti-caddy` with a lazy-login patch: upstream logs in
  while Caddy starts, so an unreachable controller would take every site
  down, not just the Ziti upstreams. With the patch, a Ziti upstream
  answers 502 after `dial_timeout` and recovers without a restart. Switch:
  `roles::caddy::ziti_transport` on mljr. First service: kuma
  (`uptime.mljr.eu`), 200 through Ziti. Per-service rollback: drop
  `ziti_via_caddy`. Renewal of the `caddy-mljr` certificate: see
  2026-11-21, certificate renewal.
- 2026-11-08, CI (#551): release downloads for this repo answered 503/504
  from github.com for about an hour. The custom Caddy download now retries
  (bounded, 5xx and timeouts only) and is cached per PR.
- 2026-11-08, all of nuc's Caddy upstreams over Ziti (#553-#566), one
  service or batch per PR, each tested end to end: sudoku (first behind
  AppSec), grafana (first behind Authelia), forgejo (first with large
  transfers), the demos, the plain upstreams (godrive-demo, csp-reports,
  umami, nocturne, sure, glucava), the Authelia batch (defectdojo,
  backup-dashboard, mail-archiver, speedtest), and service-template.
  - `ziti_ports: {<key>: <port>}` adds Ziti-only services for an entry's
    other ports. Forgejo SSH is `forgejo-ssh.nuc.int.mljr.eu:2222`, only
    over Ziti; `SSH_DOMAIN` points at it (#560).
  - Staging vhosts (`dev.<domain>`, port + 10000 on nuc) dial
    `<name>-staging.nuc.int.mljr.eu` (#565). `ziti_staging: true` does that
    for entries whose prod runs on mljr itself (homepage, ui-showcase),
    and `reverse_proxy catalog:<name>` in `caddy_extra_config` resolves to
    an entry's upstream, over Ziti when it is (homepage's `/umami`, #566).
  - Fixes found on the way: tofu `role_attributes` perpetual diff (#554);
    controller and routers restarted on every deploy, now only on a config
    change or a certificate within 30 days of expiry (#557); Caddy's own
    log roll is denied by SELinux on EL10 (`httpd_t` may only append to
    `httpd_log_t`), so logs rotate with logrotate, copytruncate, from
    `/etc/logrotate-caddy.conf` (#556, #558).
  - Removed instead of moved: actual-budget (replaced by Sure) and
    nuc-webui; Cockpit on nuc is off and its firewall service closed (#563).
  - Left on Tailscale: every nas upstream, syncthing and Home Assistant
    (Phase 5: no router there yet).

**Rollback:** per service, point the consumer back at the Tailscale
address.
**Gate:** all category-3 services work over Ziti with default-deny, and no
scraper, backup or webhook is silently broken.

### Phase 4b: Cleanup before Phase 5 (added 2026-11-21)

Owner decision: clear the open findings from the Phase 4 gate check
first, each a small change.

- Spike teardown (docs/SPIKE_CONFIG_MGMT.md): VMs spike-a, spike-b and
  spike-hub on nuc (`/home/spike-vms`, 8.8 GB), the libvirt packages and
  the SELinux fcontext, `ziti/tofu/spike.tf` (20 resources), the
  `spike/*` branches. Deleting the VMs is irreversible: confirm first.
- Post-deploy hooks of ntfy and crowdsec run `docker restart` on every
  deploy (crowdsec-web-ui too); every mljr deploy leaves AppSec failing
  open for the restart. Restart only when their config changed.
- healthreport: the `github` collector gets a 401 (token to replace,
  owner); `crowdsec_absent nuc` looks for a container named `crowdsec`
  (nuc's is `crowdsec-nuc`).
- Images with known-exploited CVEs (CISA KEV, 3 CVEs in the 06:21
  2026-11-21 run) and one high-EPSS CVE.
- ugreen: failed UGOS units `cameramgr_serv` and `smbftpd`; the C6 test
  container `c6-host` is still running.
- CrowdSec: stale bouncer registration `caddy_poc` (PoC removed 2026-11-24).

**Gate:** healthreport shows no crit that is not an accepted risk.

### Phase 5: Appliances, OpenBolt spike and DR drill

Order: nas first, because Tailscale cannot go before it (Caddy's tailnet
fallback still serves 10 nas vhosts and Home Assistant; PR C, the
fallback removal, is parked until then), then wd_mycloud, then Home
Assistant.

- Enrol nas: a router (Docker on Unraid, host-mode tunnel; C6 showed a
  tunneler reaches only ~55-60 % of Tailscale when nas sends), its data
  and start hook on the array/flash because the root filesystem is tmpfs,
  plus `net.ipv4.tcp_notsent_lowat=131072` (already managed by
  `roles::unraid_proxy`).
- Enrol wd_mycloud (owner decision 2026-11-21): first the armv7 tunneler
  on the device, started from the clamAV boot hook (the crontab is wiped
  at every reboot). If it does not run or is unstable in testing, a hop
  hosted on **nas's** router, not nuc's: nas and wd_mycloud share the
  better physical path, while nuc reaches both through the FRITZ!Box to
  repeater segment.
- Home Assistant: nuc-hosted Ziti services forwarding to its LAN address
  (SSH, 8123, scrape target), catalog `ziti_bind`. The two Ziti add-ons
  were reviewed 2026-11-22 and not used: bertybuttface/zititunneller keeps
  its identity outside `/data` (lost on every add-on update), and
  NicFragale/HA-NetFoundry rewrites Home Assistant's DNS to the tunneler
  and runs with `hassio_role: manager`. 8123 stays on the LAN anyway, so
  an add-on would only have encrypted the nuc to Home Assistant hop.
- Test all three with a **real reboot**; earlier work found boot races only
  that way.
- Then remove the Tailscale fallbacks: PR C (Caddy tailnet fallback), the
  remaining `tail33930` transport references, the homepage Tailscale
  widget and the compose allowlists.
- OpenBolt spike (owner decision 2026-11-21). Context: the config-mgmt
  spike (2026-11-11) already chose OpenVox plus the pull deploy agent, and
  rejected OpenBolt `apply()` for the main hosts because it compiles on
  the controller and so needs every host's eyaml key. The spike asks
  whether OpenBolt still adds a measurable benefit as a laptop tool for
  bootstrap, enrolment and the appliance work that today runs as proxy
  `exec` on nuc's node block. Write the criteria before starting:
  lines of shell and exec glue it replaces, steps to onboard a host or an
  appliance, wall time, what it needs on the target (agent or not, for
  `apply()` too), where secrets and keys must live, and failure
  diagnostics. Compare against the current scripts
  (`scripts/ziti-enroll-*.sh`, `openvox-sync.sh`, the proxy `exec`
  resources). Drop OpenBolt if the benefit is none, negligible, or too
  small for the work of adopting it. Criteria, test cases and results:
  docs/OPENBOLT_SPIKE.md (criteria written and spike run 2026-11-22:
  dropped, no clear win over the current scripts and proxy execs).
- Full DR drill: rebuild one host from a fresh OS using only the DR target
  inputs. Committed Go binaries are part of the DR chain (the owner wants
  them built from source at deploy time; see backlog).

**Rollback:** appliances fall back to Tailscale and the existing proxy
`exec` pattern, which stays in the repo until this gate passes.
**Gate:** nas, wd_mycloud and Home Assistant are reachable over Ziti and
survive a real reboot; the Tailscale fallbacks are gone; the DR drill
passes; the OpenBolt spike ends with adopt or drop, against its written
criteria.

**Gate result, 2026-11-26: go to Phase 6** (proposed; owner decision with
the merge of this change). Each criterion:

- **Appliances over Ziti, real reboot: pass.** nas has its own router
  (#673-#676, 9 vhosts and its management SSH over Ziti), wd_mycloud runs
  `ziti-edge-tunnel run-host` on the device (#679-#682), Home Assistant is
  bound through nuc's router (#678). The owner rebooted all three on
  2026-11-22; each came back without intervention (nas router after about
  4.5 min, wd_mycloud's services after about 5 min, Home Assistant after
  2 min).
- **Tailscale fallbacks gone: pass.** Caddy's tailnet fallback is removed
  and an upstream without a Ziti transport fails the compile (#683); every
  m2m path, the CI path and the deploy path left the tailnet (#685-#699,
  #725-#729). Live check 2026-11-26: no TCP connection to or from a
  100.64.0.0/10 address on mljr, nuc, ugreen or nas, and tailscale0
  carries only tailscaled's own 2-20 KB per minute. Left on purpose until
  the end of the plan (owner decision 2026-11-25): tailscaled itself,
  `roles::ugreen_tailscale`, wd_mycloud's tailscale update exec, and
  Unraid's own listeners on nas's tailnet address. The last dead default
  (`roles::backup::ugreen_host` 100.100.10.4) goes with this change.
- **DR drill: pass** (docs/DISASTER_RECOVERY.md, "DR drill 2026-11-25").
  An agent host was rebuilt from a fresh OS with only the runbook,
  restored from ugreen with matching checksums; findings fixed in #731,
  #732, #734, #735. Not drilled: the controller restore inside an mljr
  rebuild (tested on its own 2026-11-07, docs/ZITI_DR.md), ugreen's UGOS
  bootstrap, wd_mycloud after a firmware reset (written as an untested
  outline).
- **OpenBolt spike: drop** (#695, docs/OPENBOLT_SPIKE.md).

Metrics against the Phase 0 baseline (docs/ZERO_TRUST_INVENTORY.md):

| Metric | 2026-11-03 | 2026-11-26 |
|---|---|---|
| Shell glue in `openvox/` | 167 files, 5,955 lines | 194 files, 6,688 lines |
| `exec` resources | 113 | 136 |
| Puppet manifests | 5,646 lines | 7,213 lines |
| Go tools | 15 commands, 13,660 lines | 24 commands, 20,433 lines |
| Helper scripts | 13 | 35 |
| Steps to onboard a host | 6 manual prerequisites, incl. interactive Tailscale enrolment and console approval | 6, none interactive outside the repo: OS (+ upgrade, reboot), OpenVox, eyaml key, apply, router enrol, tofu apply; plus node file, `site.pp` block, role class, and the host in 8 script and validator host lists (seen in the drill) |
| Deploy wall time | 180-866 s per workflow, hosts in sequence | last agent apply 219 s (nuc), 225 s (mljr), 335 s (ugreen), hosts in parallel |
| Tailscale name references | 130 in 85 files | 20 in 9 files, none a transport (docs history, spec assertions that it is absent, test fixtures, CI facts' FQDN) |
| Hardcoded tailnet IPs | about 40 | none in live config: comments, docs history and test fixtures only |
| LAN throughput nas to ugreen | 99 Mbit/s | not re-measured at this gate (C6 LAN fix, 2026-11-09: LAN links direct, nuc to ugreen about 900 Mbit/s); re-measure at the final gate |

Growth in shell, execs and Go is the Ziti work itself (enrol scripts,
the proxies, mesh exporter, console proxy, deploy agent, catalog diff).
Qualitative: a DR drill from the docs alone now works for an agent host;
trust boundaries are Ziti policy, firewalld, Authelia and app logins, three
of the four in git (was two); a default-deny failure shows up as a dial
error naming the service, and `ziti edge policy-advisor` or the read-only
console says why. The one-page access flow is Phase 8's.

Carried over: nas opkssh after a reboot (`roles::nas_opkssh` came after the
reboot test; check at the next nas reboot); committed Go binaries built
from source at deploy time (backlog, owner security item); a new host has
to be added to 8 host lists by hand; the oxicloud volumes on ugreen (delete
awaits the owner); VictoriaMetrics and Loki on nuc listen on 0.0.0.0
(Phase 7).

### Phase 6: Identity provider PoC (Zitadel vs Authelia)

- Write pass/fail criteria first. Must serve all three human logins: web
  apps (OIDC at Caddy), the Ziti network login (external JWT signer,
  C15) and SSH (opkssh as an OIDC client, C14). Candidate wins: SCIM,
  passkey-first login, device-code login for headless devices, audit log.
  Authelia stays unless it fails one of the three logins or Zitadel wins
  clearly.
- Costs to weigh: Postgres in the DR chain, migrating the existing OIDC
  clients (Unraid, Sure, Actual, DefectDojo and others), AGPL-3.0.

**Rollback:** Authelia keeps running until cutover; revert the OIDC client
configs.
**Gate:** adopt Zitadel only on a clear win. Otherwise stay on Authelia.

**Gate result, 2026-11-26: stay on Authelia** (proposed; owner decision
with the merge of this change). Decided on paper, without a Zitadel
deployment: the rule above can only flip on a failed login or a clear win,
and neither needs a PoC to rule out.

Pass/fail, the three human logins (Authelia v4.39.28 on mljr):

- **Web apps, OIDC behind Caddy: pass.** 9 OIDC clients live (sure,
  paperless, grafana, unraid, forgejo, mail-archiver, dockhand, plus the
  two below), forward auth for the other vhosts.
- **Ziti network login, external JWT signer (C15): pass** since
  2026-11-07, public client `ziti`.
- **SSH via opkssh (C14): pass**, public client `opkssh`, used daily
  fleet-wide.

Candidate wins for Zitadel:

| Feature | Zitadel | Authelia 4.39 | Win? |
|---|---|---|---|
| SCIM | SCIM 2.0 server (preview) | none | no: one human user, no app here provisions over SCIM |
| Passkey-first login | yes | yes since 4.39 (`webauthn.enable_passkey_login`), counts as one factor; full 2FA still asks for the password | small |
| Device-code login (RFC 8628) | yes | yes since 4.39 | no |
| Audit log | event-sourced, queryable | auth events in the container log, already in Loki | small |

Beyond the three logins, what Zitadel offers lab-wide, and whether it
would help here:

- **User management for more than one person:** self-service sign-up and
  invites, organisations, project roles granted per user and sent as
  claims, an admin UI. Authelia's users file is edited by hand. The only
  real gain on this list, and only once family or guests get accounts
  (Immich, Paperless, Nextcloud sharing).
- **Upstream IdPs (login with GitHub, Google, another OIDC or SAML IdP):**
  Authelia has no brokering. Useful for guests, not for the owner.
- **SAML apps:** Zitadel is a SAML IdP; Authelia's SAML is only in
  planning. No app in this lab needs SAML today.
- **Service accounts (JWT profile, PAT, client credentials) and token
  exchange (RFC 8693):** m2m here is Ziti identities plus per-service
  tokens, and Authelia 4.39 has client credentials too. No gain.
- **Actions v2 (webhooks on login and token events):** e.g. an ntfy alert
  on a login from a new device. Doable today from Authelia's log in Loki.
- **IdP config through a Terraform provider:** Authelia's config is
  already in git through OpenVox. Equal.

Costs of switching: PostgreSQL plus Zitadel's separate login service (v4)
in the DR chain of the one service that admin access depends on; moving 9
OIDC clients, the Ziti JWT signer and opkssh's issuer, with every opkssh
policy and Ziti identity tied to the new issuer; AGPL-3.0 is not a problem
for private use. Two small wins do not outweigh that.

Follow-ups, Authelia side (not gate items): try `enable_passkey_login`
for the web logins (owner choice). Authelia's DR stays as it is
(`/opt/authelia`, users file and SQLite, in `roles::backup`). Revisit an IdP switch when other people get
accounts in the lab, or a SAML-only or SCIM app appears.

### Phase 7: Host-level and LAN lateral-movement controls

- firewalld default-deny inbound per host, aligned with Ziti tags.
- **Docker bypasses firewalld** for published ports through its own
  iptables chains. Published ports must bind to `127.0.0.1` or the Ziti
  interface, or be filtered in the `DOCKER-USER` chain.
- Per-stack Docker networks, restricted container egress.
- Revisit the category-2 apps that stay public for now (kuma, forgejo,
  umami, projects, glucava): put each behind Authelia, or its Phase 6
  replacement, where public access is no longer needed.
- CI compliance gate lints exposure rules (extends the existing Checkov
  pattern), including "no published port on `0.0.0.0`".

**Rollback:** per host, revert the firewalld zone and the compose network
changes.
**Gate:** no shared Docker network spans unrelated stacks, default-deny
inbound is on every host OpenVox manages, and no container publishes on
`0.0.0.0` unintentionally.

Progress, 2026-11-26:

- **Published ports (#741):** 14 containers on nuc and 7 on nas published
  on `0.0.0.0` because their compose files ignored `BIND_ADDR`; all on
  loopback now. On the LAN on purpose, with an explicit `0.0.0.0`:
  Syncthing's sync ports and immich-kiosk on nas.
  `exposure-lint` (`make test`, CI job `go`) keeps it that way.
- **nuc firewall:** the trusted zone held the whole LAN
  (`192.168.50.0/24`), so every host port was open to it. Now empty; the
  public zone allows ssh and the Ziti router (8442). firewalld's
  `StrictForwardPorts=yes` drops whatever Docker DNATs from outside, so a
  mistaken `0.0.0.0` publish stays closed. mljr keeps it off (mailcow
  publishes the mail ports). Stale ports 8080, 4859 and 4317 closed.
- **Shared Docker networks:** only `dmarc-monitor-internal`, which grafana
  joins for its dmarc datasource; intended.
- **Category-2 apps:** umami and projects are already behind Authelia;
  forgejo (OIDC login, git over HTTPS) and glucava (phone posts to its
  API) would break behind forward auth; kuma could gate its admin UI by
  path with the status page public, a small gain. Owner, 2026-11-26: no
  further change.
- **nas and ugreen inbound:** neither has firewalld (nas: Unraid, INPUT
  accepts everything, about 25 LAN listeners, most from Unraid-UI
  containers; ugreen: the UGOS firewall is off). Owner, 2026-11-26:
  iptables from OpenVox, not the Unraid UI or the UGOS firewall.
  `roles::lan_firewall` (ugreen) and `roles::nas_lan_firewall` (nas,
  driven from nuc) load one chain, `HOMELAB-INPUT`, hooked first into
  INPUT for IPv4 and IPv6; vendor chains stay. Started in **log mode**:
  nothing is blocked, new unicast traffic outside the lists gets a
  `homelab-in: ` kernel line (Loki: `{host=~"nas|ugreen"} |= "homelab-in:"`).
  About a week later the logs decide the port lists (SMB, NFS, the UGOS
  and Unraid web UIs), then `mode: enforce`.
- **Container egress, plan (owner, 2026-11-26):** (1) databases and
  caches on `internal: true` networks; (2) containers to the LAN and the
  host denied by default (firewalld policy on nuc, `DOCKER-USER` on nas
  and ugreen), log mode first; exceptions per stack by a fixed bridge
  name (Alloy to Home Assistant, Kuma's LAN monitors, Syncthing);
  (3) per-container internet allowlists dropped, except for a single
  high-risk container if one shows up. All log modes switch to
  enforcing together.
- **Container egress, step 1 (2026-11-27):** the databases and caches of
  every compose stack but dmarc-monitor and mailcow sit on a
  `<stack>-backend` network with `internal: true` (#746-#748). Immich's
  Postgres also left the host network, so 5432 no longer answers on the
  LAN. dmarc-monitor's Postgres publishes `127.0.0.1:5432` for
  healthreport, which an internal network cannot do.
- **Container egress, step 2, log mode:** `HOMELAB-FORWARD` in
  `DOCKER-USER` (nuc, nas, ugreen; mljr has no LAN) logs new connections
  from `docker0` and the compose bridges to `192.168.50.0/24`
  (`{host=~"nuc|nas|ugreen"} |= "homelab-fwd:"`). Exceptions already
  known from a conntrack snapshot: the Ziti proxy sidecars dialing the
  routers (tcp 8442, every host) and Syncthing on nas syncing with LAN
  peers (22000). Host-network containers (Alloy, the routers) do not pass
  FORWARD. IPv4 only; mljr's containers have IPv6 on docker0.
- **Container egress, step 2b, containers to the host (log mode):**
  `HOMELAB-INPUT` has a container section: new connections from `docker0`
  and `br-+` to the host's own addresses get a `homelab-ctr: ` line
  (`{host=~"nuc|nas|ugreen"} |= "homelab-ctr:"`), exception tcp 8442 (the
  Ziti proxy sidecars dial their own host's router). Before, nas and
  ugreen allowed `br-+` wholesale and nuc's docker zone is `ACCEPT`. nuc
  runs the chain with `input_scope: containers`: only the container
  section, everything else returns to firewalld. Some container-to-host
  flows seen in conntrack are NAT hairpins to published ports (Hawser on
  nas to the docker0 gateway) and never reach INPUT; the log shows what
  does. Tested with real traffic through a bridge and a second network
  namespace: log mode passes everything, enforce passes the exception and
  rejects the rest.
- **Enforce, step 1 (2026-12-27, #810):** a month of logs (7 days
  queried) decided the lists. ugreen enforces host input, container input
  and egress: the default ports, Tailscale's direct UDP 41641 (the
  emergency path), and UGOS 9999/9443 from the LAN (the UGREEN app's
  local access; Home Assistant's UGREEN integration was removed). New in both roles: `source_rules` (`proto:port@cidr`,
  each in the family of its cidr) and bare-protocol exceptions (`icmp`).
  nas gets its lists in log mode first (owner decisions): SMB 139/445 and
  WS-Discovery 3702 from the LAN (IPv4, link-local, ULA), iperf3 5201
  from Home Assistant. nuc's egress allows ICMP (Kuma's LAN ping
  monitors). Everything else seen was SSDP and NAT-PMP replies, NetBIOS
  from wd_mycloud, UGOS UPnP probes, mDNS, and Syncthing dialing its own
  host or NAT-mapped ports nothing listens on. Enforce drops multicast
  and broadcast too, which log mode never logged.
  Step 2, after a day of ugreen: nas and nuc to enforce.
- **CI exposure lint (2026-12-27, #810):** `exposure-lint`
  (`tools/internal/exposure`, CI job `go`, `make test`) replaces the awk
  port check. Compose files are parsed as YAML: a published port must
  name loopback (`${BIND_ADDR:-127.0.0.1}`, `127.0.0.1`); a literal
  address (0.0.0.0, a LAN or public IP, the docker0 gateway), host
  network or PID namespace, `privileged`, the Docker socket and an
  external network each need an entry with a reason in
  `services/exposure-allowlist.yml` (42 today), and a stale entry fails.
  Ziti: no `#all` in identityroles, `#all` in serviceroles only in the
  service edge router policy, and the break-glass LAN service is dialed
  only by `#lan-breakglass` and is not an `#admin-service`.

### Phase 8: Final gate

- Confirm Tailscale's final role: break-glass only (expected), or remove it.
- Confirm SSH through the IdP (opkssh, C14), or move to an SSH CA with an
  OIDC provisioner if opkssh did not hold up in Phases 4 to 7.
- Re-measure every metric against the Phase 0 baseline.
- Remove the proxy `exec` pattern and any Tailscale-only code paths that are
  no longer used.

Progress, 2026-11-27 (the gate itself waits for Phase 7's enforcement):

- **Access flow on one page:** docs/ACCESS_FLOW.md. The qualitative metric
  was "no" at the baseline.
- **Tailscale's final role, revised 2026-12-21:** keep `tailscaled` as
  emergency access for now (docs/BREAKGLASS.md). The code listed below stays
  while it does. Superseded: owner decision 2026-11-25, uninstall
  `tailscaled` everywhere at the end of the plan; it carries no traffic
  today. The code that goes with it: `roles::ugreen_tailscale`, wd_mycloud's
  tailscale update, watchdog, cron and boot-hook scripts (the Ziti tunneler
  there has its own watchdog in `wd_mycloud_ziti`), the Tailscale upgrade timer
  in `dnf-upgrade-apply.sh`, `10-wait-tailscale.conf` cleanup in
  `roles::base`, `tailscaled.service` in Caddy's unit, the `tailscale+`
  interface in the firewall lists, and the FQDN in the CI facts.
- **SSH through the IdP:** opkssh has been the daily path since 2026-11-07
  on all agent hosts and nas, and it carried the DR drill; no SSH CA needed.
- **Metrics:** the static ones are in the Phase 5 gate table; the ports
  reachable from the LAN and the throughput are measured after Phase 7's
  enforcement, because nas and ugreen are still in log mode.

Progress, 2026-12-28 (Phase 7 enforced on nas, nuc and ugreen):

- **SSH through the IdP: confirmed by the owner.** opkssh is the final
  design, no SSH CA.
- **Tailscale's final role: confirmed by the owner,** emergency access
  only. The IaC keeps it working (`roles::ugreen_tailscale`, the
  wd_mycloud updater, watchdog and boot hook, the Tailscale step in
  `dnf-upgrade-apply.sh`, `tailscale+` and udp 41641 in the LAN firewall)
  and depends on it nowhere else: #911 removed Caddy's ordering after
  `tailscaled.service`, the old docker drop-in cleanup and the stale
  Tailscale comments. The proxy `exec` pattern for the appliances runs
  over Ziti SSH since Phase 5 (nas-mgmt, wd-mycloud); nothing of its
  Tailscale fallback is left.
- **Ports reachable from the LAN** (`nmap -Pn -p- -T4`, TCP, from nuc as a
  plain LAN client, nuc itself from nas):

  | Host | Reachable from the LAN |
  |---|---|
  | nuc | 22, 8442 |
  | ugreen | 22, 139, 445, 8442, 9443, 9999, 22000 |
  | nas | 22, 80, 443, 139, 445, 3702, 7282, 8442, 22000 |

  The first nas scan also found six Docker-published container ports past
  enforce mode (11000 Nextcloud apache, 3054 Dockhand, 5801/5804 AIO GUIs,
  3000 Immich-Kiosk, 7282): Docker DNATs published ports before INPUT.
  #909 rejects the LAN on them in DOCKER-USER (`published_mode`), except
  Syncthing 22000 and the AIO admin UI 7282 (break-glass); the rescan
  matches the table. Ziti reaches the services on 127.0.0.1. Before
  Phase 7 every listener on these hosts was reachable from the LAN.
- **LAN throughput nas to ugreen,** direct (iperf3 on a temporary port,
  3 x 10 s each way, idle link, 2026-12-28 15:40): nas to ugreen 65, 77,
  77 Mbit/s; ugreen to nas 151, 202, 247 Mbit/s. Baseline 99 Mbit/s. The
  path crosses the FRITZ!Box Wi-Fi mesh twice (docs/HOME_NETWORK.md), so
  the spread is the mesh and the household on it; the LAN firewall only
  decides new connections and adds nothing to an established flow. A
  first try next to the appdata backup sync (about 250 Mbit/s from nas)
  spread from 13 to 108 Mbit/s. nuc and ugreen over Ziti: 633 to 748
  Mbit/s (7-day average of the iperf collector).
  The asymmetry is the Wi-Fi mesh link on nas's side (Repeater 3000 AX
  towards the switch side), not TCP: nas to ugreen with cubic gave 43-63
  Mbit/s at 410-630 ms RTT under load (a deep queue in front of a ~75
  Mbit/s link), BBR 73 Mbit/s at 110-210 ms, four parallel streams 56 in
  total. Wi-Fi link rates are per direction. A cable or powerline between
  the two sides is the only real fix; the backups run at night since #912.

**Gate result, 2026-12-28: Phase 8 passed** (owner decision). Tailscale is
emergency access only and nothing in the IaC depends on it; SSH goes
through the IdP (opkssh); every host is default deny on the LAN, Docker's
published ports on nas included; the metrics are re-measured above and
the LAN throughput did not regress through Ziti or the firewall (the
direct path is the Wi-Fi mesh). Follow-ups stay in #810: the drop-log
reviews, the Nuclei load check and the backup window.

## Metrics

Baselined in Phase 0 and re-measured at every gate.

**Quantitative**

- Lines of custom shell and exec glue in `openvox/`.
- Number of Go tools we maintain.
- Steps to onboard a new host.
- Steps to onboard a new service (target: one catalog entry plus one
  command).
- Wall time for a full check and a full apply.
- Ports and services reachable from any single host.
- LAN throughput nas to ugreen (must not regress materially).

**Qualitative**

- Can the whole access flow be explained on one page?
- Can a DR drill be done from the docs alone?
- Are failures easy to diagnose (a default-deny failure must not look like
  "service down")?
- How many distinct trust boundaries are there to reason about?

## Open items, deferred to PoC exit criteria on purpose

- Whether the wd_mycloud armv7 tunneler runs at all, and how nas enrols.
  (Phase 5; fallback for wd_mycloud is a hop on nas's router.)
- Whether the Ziti OpenTofu provider covers the needed resources. (C3:
  yes, with the constraints above.)
- Whether GitHub Actions OIDC works as a Ziti external JWT signer. (Phase
  3: yes. CI no longer reaches any host since #619 and #620.)
- How Caddy on mljr reaches backends over Ziti (tunneler intercept vs SDK).
  (SDK: the ziti-caddy transport, Phase 4.)
- Whether `apply()` in OpenBolt needs an agent on the target, and whether
  OpenBolt adds anything at all (Phase 5 OpenBolt spike).
- Effort estimate per phase, filled in at each gate.

## Research sources (2026-11-03)

- [OpenVox docs](https://docs.openvoxproject.org/), [OpenBolt repo](https://github.com/OpenVoxProject/openbolt), [first OpenBolt packages (Dec 2025)](https://voxpupuli.org/blog/2025/12/17/openbolt-packages-available/)
- [ZITADEL repo](https://github.com/zitadel/zitadel)
- [OpenZiti HA operations](https://openziti.io/docs/reference/ha/operations/), [ziti-tunnel-sdk-c](https://github.com/openziti/ziti-tunnel-sdk-c), [ziti-ssh](https://github.com/netfoundry/ziti-ssh), [HA advertise-address issue](https://github.com/openziti/ziti/issues/3588)
- [NetFoundry Terraform provider](https://support.netfoundry.io/hc/en-us/articles/41001773388429-Infrastructure-as-Code-IaC-with-Terraform-NetFoundry-Cloud-v8), [declarative Ziti config discussion](https://openziti.discourse.group/t/declarative-configuration-with-files/3393)
- [FRITZ!Box LAN guest access](https://fritz.com/en/apps/knowledge-base/FRITZ-Box-5530/949_Setting-up-LAN-guest-access-in-the-FRITZ-Box)
- Go IaC re-check: [go-ansible](https://go-ansible.github.io/), [gossh](https://github.com/krilor/gossh)
