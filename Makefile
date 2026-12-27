################################################################################
# Homelab Automation — Test Runner + OpenVox Deploy
#
# Testing:
#   make test              Fast local tests — no Docker needed (CI default)
#   make test-services     Ping all production services (requires VPN/OpenZiti)
#   make test-openvox-unit Catalog tests in the pinned OpenVox VoxBox image
#   make test-openvox-caddy-render Render and validate a fixture Caddy catalog
#
# OpenVox deploy (the real production deploy path - see openvox/README.md):
#   make openvox-check-<host>    Noop against one host (mljr|nuc|ugreen)
#   make openvox-deploy-<host>   Real apply against one host
#   make openvox-check / openvox-deploy   Same, against all 3 hosts in parallel
#   make openvox-recovery HOST=<mljr|nuc> SERVICE=<name>[,<name>...]
#   make openvox-rollback HOST=<host> [STEPS=1]
#
# Secret rotation (see scripts/rotate-eyaml-secret.sh):
#   make rotate-secret-dry-run [KEY=vault_x]   Preview only, nothing written
#   make rotate-secret [KEY=vault_x]           Full flow, confirmed at each step
#   make copy-secret KEYS=vault_a,vault_b FROM=nuc TO=mljr,ugreen  Copy existing secrets to more hosts
#   make add-secret KEY=vault_x HOSTS=nuc[,mljr] [GEN=hex:32]   Add a NEW secret (pasted, or generated)
#   make add-secret-line KEY=vault_x          Append ONE line to a multi-line secret (keeps the others)
#
# `ansible/` (the pre-OpenVox implementation) was removed 2026-09-02 after
# a full parity audit confirmed every role had a real OpenVox equivalent -
# see the top-level README.md's "Migrating from Ansible" section, or
# `git log` before that date for the original tree.
################################################################################

.PHONY: test test-quick test-services test-services-verbose test-healthreport test-openvox-unit test-openvox-caddy-render \
        help \
        _check-validate _check-syntax _check-compose _check-binaries _check-exec-bits _check-exposure _check-breakglass \
        openvox-check openvox-deploy openvox-recovery openvox-rollback \
        rotate-secret rotate-secret-dry-run add-secret add-secret-line copy-secret catalog-diff catalog-check

################################################################################
# DEFAULT: fast local tests (no Docker)
################################################################################

test: _check-validate _check-syntax _check-compose _check-binaries _check-exec-bits _check-exposure _check-breakglass
	@echo ""
	@echo "All fast tests passed."

## OpenVox catalog tests (no hosts, secrets, or Tailscale access).
## The image digest is pinned and contains OpenVox 8.28.1.
test-openvox-unit:
	@docker run --rm -v "$(CURDIR)/openvox:/repo" \
	  ghcr.io/voxpupuli/voxbox@sha256:704dfe406a3f2f16d0b2a4d71fb4de4b72a9768df1e1cda06134240e5f01dc3c \
	  spec SPEC=spec/classes

## Render a varied fixture catalog and validate its assembled Caddyfile.
test-openvox-caddy-render:
	@./scripts/test-openvox-caddy-render.sh

## 1. Pre-commit service definition validation (port/domain uniqueness etc.)
_check-validate:
	@echo "==> [1/3] Service definition validation"
	bash ./.githooks/pre-commit

## 2. OpenVox manifest/template syntax check
_check-syntax:
	@echo "==> [2/3] OpenVox syntax check"
	@if ! command -v puppet >/dev/null 2>&1; then \
	    echo "SKIP  puppet not found (install openvox-agent to enable, see scripts/install-openvox.sh)"; \
	else \
	    puppet parser validate openvox/manifests/site.pp \
	      openvox/modules/role/manifests/*.pp \
	      openvox/modules/roles/manifests/*.pp \
	      openvox/modules/roles/manifests/services/*.pp \
	      openvox/modules/roles/manifests/services_nas/*.pp && \
	    find openvox/modules/roles/templates -type f -name '*.epp' -print0 \
	      | xargs -0 -n1 puppet epp validate; \
	fi

## 3. YAML lint on all docker-compose.yml files
## 4. Committed Go binaries are byte for byte the build of their source
_check-binaries:
	@echo "==> [4/4] Committed Go binaries vs source"
	bash ./scripts/service-binary.sh check

## 5. Scripts with a shebang are executable in git (core.fileMode=false
##    clones silently commit them as 100644)
_check-exec-bits:
	@echo "==> [5/7] Executable bits of scripts/"
	bash ./scripts/check-exec-bits.sh

## 6. Exposure rules (tools/internal/exposure): published ports name a safe
##    host address (Docker's bare "8080:80" binds 0.0.0.0 and bypasses the
##    host firewall), escape hatches are in services/exposure-allowlist.yml,
##    Ziti policies are scoped
_check-exposure:
	@echo "==> [6/7] Exposure rules (services/, ziti/tofu/)"
	cd tools && go test ./internal/exposure/ && go run ./cmd/exposure-lint ..

## 7. The break-glass SSH alert covers every key in breakglass_pubkeys
_check-breakglass:
	@echo "==> [7/7] Break-glass alert vs breakglass_pubkeys"
	bash ./scripts/check-breakglass-alert.sh

_check-compose:
	@echo "==> [3/3] docker-compose.yml syntax"
	@find services -name "docker-compose.yml" -print0 \
	    | xargs -0 -I{} sh -c 'python3 -c "import yaml,sys; yaml.safe_load(open(sys.argv[1]))" {} \
	      && echo "OK  {}" || (echo "FAIL  {}" && exit 1)'

################################################################################
# Production service reachability (requires OpenZiti / VPN)
################################################################################

test-services:
	@echo "==> Checking production service reachability"
	cd tools && go run ./cmd/check-services $(SERVICE_ARGS)

test-services-verbose:
	@echo "==> Checking production service reachability (verbose)"
	cd tools && go run ./cmd/check-services --verbose

# Health report unit tests. Pure logic (severity rules + run-over-run diff),
# no network and no container needed.
test-healthreport:
	@echo "==> Health report: severity rules, diff engine, LLM validation"
	cd tools && go test ./internal/healthreport/...
	@echo "==> Health report: log signature normalization, maintenance windows"
	cd tools && go test ./internal/healthreport/collectors/...

################################################################################
# OpenVox (Puppet-family) - the real production deploy path.
# The targets below push from the laptop via openvox-sync.sh; CI does not
# (deploy.yml only creates requests for the deploy agents).
# nas/wd-mycloud have no agent at all and are driven by exec resources
# declared on nuc's own node block instead (see openvox/manifests/).
################################################################################

OPENVOX_HOSTS      := mljr.ziti nuc.ziti ugreen.ziti

# Runs all 3 hosts in parallel (xargs -P4), then prints one pass/fail line
# per host so a `make openvox-check`/`openvox-deploy` run has a scannable
# fleet-wide result instead of just each host's own banner buried in the
# (now per-line-prefixed, see openvox-sync.sh) combined output above it.
# Exits non-zero if any host failed - fine to use in a script/CI context.
# The opkssh key is checked once up front (scripts/opk-ready.sh), not by
# each parallel openvox-sync.sh, so an expired key means one login.
define openvox_run
	@./scripts/opk-ready.sh
	@results=$$(mktemp); \
	echo "$(OPENVOX_HOSTS)" | tr ' ' '\n' | OPK_SKIP=1 xargs -P4 -I{} sh -c \
	  './scripts/openvox-sync.sh {} $(1); echo "{} $$?" >> '"$$results"; \
	echo ""; \
	echo "==> fleet summary ($(1)):"; \
	fail=0; \
	while read -r host code; do \
	  label=$${host%%.*}; \
	  if [ "$$code" = "0" ]; then \
	    echo "    $$label: OK"; \
	  else \
	    echo "    $$label: FAILED (exit $$code)"; \
	    fail=1; \
	  fi; \
	done < "$$results"; \
	rm -f "$$results"; \
	exit $$fail
endef

openvox-check:
	$(call openvox_run,noop)

openvox-deploy:
	$(call openvox_run,apply)

openvox-recovery:
	@test -n "$(HOST)" && test -n "$(SERVICE)" || (echo "Usage: make openvox-recovery HOST=<mljr|nuc> SERVICE=<service>[,<service>...] [FROM=pcloud|ugreen]" >&2; exit 2)
	@OPENVOX_RECOVERY_SERVICES="$(SERVICE)" OPENVOX_RECOVERY_FROM="$(FROM)" ./scripts/openvox-sync.sh "$(HOST).ziti" apply

# Rolls a host's `production` symlink back to a previous release and
# re-applies (see scripts/openvox-rollback.sh). STEPS defaults to 1 (the
# release immediately before the current one).
openvox-rollback:
	@test -n "$(HOST)" || (echo "Usage: make openvox-rollback HOST=<mljr|nuc|ugreen> [STEPS=1]" >&2; exit 2)
	@./scripts/openvox-rollback.sh "$(HOST).ziti" $(if $(STEPS),$(STEPS),1)

# Single-host convenience targets, e.g. `make openvox-check-mljr`.
openvox-check-mljr:
	@./scripts/openvox-sync.sh mljr.ziti noop

openvox-check-nuc:
	@./scripts/openvox-sync.sh nuc.ziti noop

openvox-check-ugreen:
	@./scripts/openvox-sync.sh ugreen.ziti noop

openvox-deploy-mljr:
	@./scripts/openvox-sync.sh mljr.ziti apply

openvox-deploy-nuc:
	@./scripts/openvox-sync.sh nuc.ziti apply

openvox-deploy-ugreen:
	@./scripts/openvox-sync.sh ugreen.ziti apply

# Explicit staging deployment on nuc. Usage:
#   make openvox-staging SERVICE=homepage
openvox-staging:
	@test -n "$(SERVICE)" || (echo "Usage: make openvox-staging SERVICE=<service>[,<service>...]" >&2; exit 2)
	@OPENVOX_STAGING_SERVICES="$(SERVICE)" ./scripts/openvox-sync.sh nuc.ziti apply

# Keep the vendored OpenVox files tree equal to the deployable assets in
# services/. `make test` checks this automatically; use this target after
# changing a generic service Compose/config file.
sync-openvox-services:
	@./scripts/sync-openvox-service-files.sh sync

# Interactive vault_* secret rotation - see scripts/rotate-eyaml-secret.sh.
# Usage: make rotate-secret [KEY=vault_some_key]
#        make rotate-secret-dry-run [KEY=vault_some_key]  — stop after the
#        ciphertext diff, no commit/push/PR/deploy.
rotate-secret:
	@bash ./scripts/rotate-eyaml-secret.sh $(KEY)

# Usage: make add-secret-line KEY=vault_some_key  (e.g. vault_pdf_passwords)
add-secret-line:
	@test -n "$(KEY)" || { echo "usage: make add-secret-line KEY=vault_x"; exit 2; }
	@bash ./scripts/rotate-eyaml-secret.sh --append $(KEY)

# Usage: make add-secret KEY=vault_some_key HOSTS=nuc[,mljr,ugreen] [GEN=hex:32]
add-secret:
	@test -n "$(KEY)" -a -n "$(HOSTS)" || { echo "usage: make add-secret KEY=vault_x HOSTS=nuc[,mljr] [GEN=hex:32]"; exit 2; }
	@bash ./scripts/rotate-eyaml-secret.sh --new $(KEY) --hosts $(HOSTS) $(if $(GEN),--generate $(GEN))

comma := ,
# Catalog diff of this checkout against a ref, per host, without hosts or
# secrets (scripts/catalog-diff.sh). Usage: make catalog-diff [BASE=origin/main]
catalog-diff:
	@./scripts/catalog-diff.sh --ref $(or $(BASE),origin/main)

# What a deploy of this checkout would change: catalog diff from each
# host's deployed commit (deploy.yml check mode runs the same).
# Usage: make catalog-check [HOSTS="nuc mljr"]
catalog-check:
	@./scripts/catalog-check.sh $(HOSTS)

# Copy existing secrets to more hosts - see scripts/copy-eyaml-secret.sh.
# Usage: make copy-secret KEYS=vault_a[,vault_b] FROM=nuc TO=mljr[,ugreen] [DRY_RUN=1]
copy-secret:
	@test -n "$(KEYS)" -a -n "$(FROM)" -a -n "$(TO)" || { echo "usage: make copy-secret KEYS=vault_a[,vault_b] FROM=nuc TO=mljr[,ugreen] [DRY_RUN=1]"; exit 2; }
	@bash ./scripts/copy-eyaml-secret.sh $(if $(DRY_RUN),--dry-run) --from $(FROM) --to $(TO) $(subst $(comma), ,$(KEYS))

rotate-secret-dry-run:
	@bash ./scripts/rotate-eyaml-secret.sh --dry-run $(KEY)

################################################################################
# Housekeeping
################################################################################

# Quick help
help:
	@echo "Testing:"
	@echo "  make test                    — fast local tests (no Docker)"
	@echo "  make test-services            — ping production services (needs VPN)"
	@echo "  make test-services-verbose    — same, verbose"
	@echo "  make test-healthreport        — health report unit tests"
	@echo ""
	@echo "OpenVox deploy (requires OpenZiti, see openvox/README.md):"
	@echo "  make openvox-check-<host>    — noop, one host (mljr|nuc|ugreen)"
	@echo "  make openvox-deploy-<host>   — real apply, one host"
	@echo "  make openvox-check           — noop, all hosts (parallel)"
	@echo "  make openvox-deploy          — real apply, all hosts (parallel)"
	@echo "  make openvox-recovery HOST=<mljr|nuc> SERVICE=<name>[,<name>...]"
	@echo "  make openvox-rollback HOST=<host> [STEPS=1]"
	@echo "  make openvox-staging SERVICE=<name>[,<name>...]  — nuc only"
	@echo "  make sync-openvox-services   — sync openvox/ tree with services/"
	@echo ""
	@echo "Secret rotation:"
	@echo "  make rotate-secret-dry-run [KEY=vault_x]  — preview ciphertext diff only, nothing written"
	@echo "  make rotate-secret [KEY=vault_x]          — full flow: encrypt, PR, confirmed merge + deploy"
