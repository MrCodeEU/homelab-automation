# Committed Go binaries: plan

Status: decided 2026-12-25 (#810): **Phase 1 only.** Phase 2 is rejected,
see "Decision" at the end. Phase 1 is implemented: `tools/binaries.txt`
lists the binaries, `scripts/service-binary.sh check` rebuilds and
compares them.

## The problem

Twelve statically linked Go binaries from `tools/cmd/` were tracked by
`.src-sha256` sidecars (17 were committed in total, see below):

| Kind | Binaries | Where they come from |
|---|---|---|
| Host binaries (Puppet installs the file) | deploy-agent, home-ip, provision-kuma, ziti-notify, ziti-renew, ziti-tcp-proxy | `openvox/modules/roles/files/<role>/` |
| Service binaries (a Dockerfile `COPY`s them into a locally built image) | healthreport, backup-dashboard-collect, paperless-mail-export, speedtest-metrics, ziti-console-proxy, ziti-mesh-exporter | `services/<name>/`, plus a synced copy under `openvox/modules/roles/files/services/` |

Five more committed binaries had no sidecar at all and were not checked
by anything: csp-reports, provision-syncthing (in a hook directory) and
the three `schedule-merge` binaries, whose file name differs from their
command (`schedule-merge-unraid*`). Phase 1 lists all 17 explicitly.

The current tree holds about 155 MB of binaries; `.git` is 275 MB, after 91
commits that rebuilt binaries.

The owner's concern is that a binary in git cannot be reviewed. The
interim guard, `scripts/service-binary.sh check` with a `.src-sha256`
sidecar per binary, does not close that gap:

- The sidecar is a hash of the **source**. CI checks that the source did
  not change since someone last ran `build`. It never looks at the binary.
  A binary built from different source, or replaced by hand, passes as
  long as its sidecar was written by `build`.
- The committed binaries cannot be tied to their commit at all. Go stamps
  VCS information into every build by default, and each committed binary
  carries the revision of the commit *before* it plus `vcs.modified=true`
  (`go version -m openvox/modules/roles/files/deploy_agent/deploy-agent`).

## Findings (2026-12-25)

1. **The builds are reproducible.** With `-buildvcs=false`, a build on the
   owner's machine (Go 1.27.3 from mise) and one in the official
   `golang:1.27.3` image produce byte-identical files for **all 12
   binaries** (all 17 after the inventory below). The existing flags (`CGO_ENABLED=0 -trimpath -ldflags '-s
   -w'`) already remove paths and debug data; VCS stamping was the only
   difference.
2. **Nothing reads the VCS stamp.** No code in `tools/` calls
   `debug.ReadBuildInfo` or uses `-X main.…`, so `-buildvcs=false`
   changes no behaviour.
3. **The toolchain is not pinned.** `tools/go.mod` says `go 1.26.0` with no
   `toolchain` line. CI (`actions/setup-go` with `go-version-file`)
   therefore builds with 1.26.0, while the binaries are built locally with
   1.27.3. A reproducibility check needs one exact toolchain:
   `toolchain go1.27.3` in `go.mod`, bumped by Renovate.
4. **Signed commits are the trust anchor.** deploy-agent verifies the PGP
   signature of every commit before it applies it (`Verify` in
   `tools/internal/deployagent/repo.go`). Whatever the design, a binary's
   identity must be fixed in an owner-signed commit; no step may depend
   on a commit authored by CI.
5. **The history stays.** Rewriting history is off the table: the commits
   are signed, and every host keeps a bare clone. Moving binaries out of
   the tree stops further growth and makes deploy-agent's fetch and export
   cheaper, but the repository does not get smaller.

## Phase 1: prove every committed binary (recommended in every case)

Small, no change to how hosts get binaries:

- `service-binary.sh build`/`build-host` add `-buildvcs=false`.
- `tools/go.mod` gets `toolchain go1.27.3`; local builds and CI then use
  the same compiler (`GOTOOLCHAIN` downloads it where needed).
- The CI `go` job rebuilds all 17 binaries from the commit and compares
  them byte for byte with the committed files. A mismatch fails the job.
  This replaces the `.src-sha256` sidecars, which are deleted.
- All binaries are rebuilt once with the new flags, in the same PR.

Result: every binary on `main` is proven to be exactly the build of the
source next to it. Anyone can repeat the check with one `go build`. A
hand-placed or wrongly built binary cannot be merged, because the merge
needs the green check.

What it does not change: binaries stay in git, each rebuild adds a few MB
per binary to the history, and Renovate bumps still need a rebuild commit
(as today).

## Phase 2 (optional): binaries out of git

Only if the owner also wants binaries gone from the repository.

### Option B: CI builds, the repo pins the sha256 (recommended)

The Caddy pattern (`caddy-build.yml`), made a one-PR flow by Phase 1's
reproducibility:

1. The author changes source and runs `scripts/service-binary.sh pin
   <cmd>`. It builds locally and writes the binary's sha256 into a pins
   file (for example `openvox/data/go-binaries.yaml`). Only the pin is
   committed; the commit is signed as usual.
2. The PR check builds every binary in CI and fails if a hash differs from
   its pin.
3. On merge, CI builds again and publishes each binary as a GitHub release
   asset named after its hash (tag `go-<cmd>-<sha12>`), unless that release
   exists.
4. Hosts: Puppet downloads the asset by its pinned hash, verifies the
   sha256, and only then replaces the installed file. For services the
   downloaded file goes into the image build context before
   `docker compose build`.

Trust: the binary is fixed by the hash in the signed commit; CI only
delivers bytes, and a CI that delivered other bytes fails the host's
sha256 check. Anyone can confirm the pin by rebuilding.

Costs and risks:

- A deploy right after merge can run before the release exists. Puppet
  keeps the old binary and retries on the next run (deploy-agent applies
  again); the deploy reports the download failure.
- Hosts need `github.com` release downloads. They already fetch the
  repository from GitHub; nas gets its files through nuc as today.
- deploy-agent replaces itself: it must download, verify and swap in one
  step, with the old binary kept until the new one is verified. Same for
  ziti-tcp-proxy and ziti-renew, which the deploy path itself depends on.

### Option A: build on each host at deploy time

Each host runs a pinned `golang` image and builds from its verified
checkout. No binary exists anywhere except on the host.

Costs, which is why this is not the recommendation:

- Every host downloads modules from the Go proxy during the deploy (or the
  repo vendors them, which adds the module source to git instead of the
  binaries).
- Builds run inside Puppet: 12 builds, longer applies, timeouts on the VPS,
  and a toolchain image of about 300 MB on every host.
- `tools/` is outside the service build contexts, so every Dockerfile and
  the services role change.
- deploy-agent cannot build itself before it exists (bootstrap).

Security-wise A adds nothing over B: with reproducible builds, B's pinned
hash already proves the binary is the source.

## Decision

Owner, 2026-12-25: **Phase 1 only.**

Phase 2 would add a delivery path that depends on GitHub. If GitHub is
down, an urgent change goes out by laptop push (`make
openvox-deploy-<host>`, see DEPLOY_AGENT.md "When GitHub is down"). With
the binaries in the tree, that push carries exactly the bytes CI verifies
once GitHub is back, because the build is reproducible: nothing gets out
of sync and nothing has to be reconciled. With option B the binary would
not be in the tree, so the laptop push would need its own way to deliver
it. Two delivery paths to maintain, and the GitHub one is the one that
fails in an emergency. What it would buy, slower repository growth and a
lighter fetch, does not outweigh that; the history does not shrink
either way.

GitHub also stays the source and the deploy path; Forgejo keeps a pull
mirror as an independent copy (DEPLOY_AGENT.md).
