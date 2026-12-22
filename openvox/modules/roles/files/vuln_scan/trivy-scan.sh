#!/usr/bin/env bash
# Scans every running container image plus the host OS packages with Trivy
# and imports each report into DefectDojo (see dd-import.sh).
#
# Trivy runs from its official container, so nothing is installed on the host
# apart from the pinned image. The container needs the Docker socket (to read
# local images, including ones built on this host) and, for the host scan, a
# read-only view of / - hence label=disable under SELinux.
#
# One DefectDojo test per target: image scans are titled with the image
# reference, the host scan "host packages". Reports include HIGH and
# CRITICAL findings, unfixed ones too; deciding what is actionable is the
# alerting side's job.
#
# A failing target never stops the others. Exit status is non-zero when any
# target failed, so the systemd unit shows up as failed.
#
# Remote mode: with DOCKER_HOST=ssh://root@<host> every docker command runs on
# that host's daemon (Trivy included), while this script and the import stay
# local. For hosts that can't run timers or scripts of their own (Unraid).
# Set TRIVY_SCAN_HOST=false there: the OS packages of such a host are not
# something Trivy can read.
#
# Usage: trivy-scan.sh [--dry-run]    (dry run: scan and summarise, no import)
# Env:   TRIVY_IMAGE    pinned Trivy container image (required)
#        DOJO_PRODUCT   DefectDojo product, normally the host name (required)
#        TRIVY_SEVERITY default HIGH,CRITICAL
#        TRIVY_SCAN_HOST default true; false skips the host package scan
#        DOCKER_HOST    scan the containers of a remote daemon (see above)
#        SO_URL         also upload each report into SecObserve (trial, so-import.sh)
set -uo pipefail

dry_run=false
if [ "${1:-}" = "--dry-run" ]; then
  dry_run=true
fi

: "${TRIVY_IMAGE:?TRIVY_IMAGE is required}"
: "${DOJO_PRODUCT:?DOJO_PRODUCT is required}"
severity="${TRIVY_SEVERITY:-HIGH,CRITICAL}"
scan_host_packages="${TRIVY_SCAN_HOST:-true}"
engagement="trivy-nightly"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
# One SecObserve login per run (so-import.sh: logins are rate-limited).
export SO_JWT_FILE="$workdir/so-jwt"

# --network host: the default bridge copies the host resolv.conf, whose only
# nameserver on a Tailscale-DNS host (mljr) is 100.100.100.100, unreachable
# from the bridge ("no route to host"), so the DB download failed for all targets.
trivy() {
  # --log-driver none: the scripts capture stdout themselves. With the default
  # json-file driver the whole JSON report also landed in Docker's log, Alloy
  # shipped it to Loki, and words like "thiserror" in CVE text became error
  # signatures on a random container name (dreamy_goldberg, funny_clarke).
  # homelab.logs=none: Alloy skips the container (see nuclei-scan.sh).
  docker run --rm --log-driver none --label homelab.logs=none --network host --security-opt label=disable \
    -v trivy-cache:/root/.cache \
    -v /var/run/docker.sock:/var/run/docker.sock \
    "$@" </dev/null
}

failed=0

# $1 test title, $2 report file
import_report() {
  if [ "$dry_run" = true ]; then
    jq -r --arg t "$1" '[.Results[]?.Vulnerabilities[]?] as $v
      | "\($t): \($v | length) findings (\($v | map(select(.Severity == "CRITICAL")) | length) critical)"' "$2"
    return 0
  fi
  local rc=0
  "$script_dir/dd-import.sh" --scan-type "Trivy Scan" --file "$2" \
    --product "$DOJO_PRODUCT" --engagement "$engagement" --test-title "$1" || rc=$?
  [ -z "${SO_URL:-}" ] || so_upload "$@"
  return "$rc"
}

# SecObserve (so-import.sh): the same filtered report as CycloneDX, SecObserve
# has no parser for Trivy's JSON. Product = the compose project of each
# container running the image (services/<name>, so mostly a catalog entry),
# product group = "<host> host"; images without a project and the host
# packages go to <host>-system. SecObserve names are unique across groups and
# products, and the catalog has an entry "nas", hence the suffix. Logged
# only, never counted as a failure.
# $1 test title, $2 report file, $3 image reference (images only).
so_group="$DOJO_PRODUCT host"
so_system="$DOJO_PRODUCT-system"
declare -A so_products=()
so_keep="$workdir/so-keep.tsv"
: > "$so_keep"

# One upload name per image and stable across nights (see so-import.sh).
so_name() {
  printf 'trivy-%s.cdx.json' "$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-200)"
}

# $1 test title, $2 product: remember the pair, also for targets that end up
# skipped or failed (so-close-stale.sh must not resolve those).
so_add_product() {
  case $'\n'"${so_products[$1]:-}"$'\n' in
    *$'\n'"$2"$'\n'*) return 0 ;;
  esac
  so_products[$1]+="$2"$'\n'
  printf '%s\t%s\n' "$2" "$(so_name "$1")" >> "$so_keep"
}

so_upload() {
  local cdx="$workdir/report.cdx.json" name product
  # Local daemon on purpose: in remote mode DOCKER_HOST points at the
  # scanned host, which cannot see $workdir.
  if ! DOCKER_HOST='' docker run --rm --log-driver none --label homelab.logs=none \
      --security-opt label=disable -v "$workdir":/work "$TRIVY_IMAGE" convert --quiet \
      --format cyclonedx --output /work/report.cdx.json "/work/$(basename "$2")" </dev/null; then
    echo "secobserve: trivy convert of $1 failed" >&2
    return 0
  fi
  name=$(so_name "$1")
  while IFS= read -r product; do
    [ -n "$product" ] || continue
    "$script_dir/so-import.sh" --file "$cdx" --product "$product" --product-group "$so_group" \
      --upload-name "$name" ${3:+--docker-image "$3"} \
      || echo "secobserve: import of $1 into $product failed (DefectDojo import unaffected)" >&2
  done <<< "${so_products[$1]:-$so_system}"
}

# $1 test title, $2 image to scan (an image ID, so it is exactly what runs)
scan_image() {
  local title="$1" target="$2" report="$workdir/image.json"
  echo "== image: $title"
  if ! trivy "$TRIVY_IMAGE" image --quiet --format json --scanners vuln \
      --severity "$severity" --timeout 10m "$target" > "$report"; then
    echo "FAILED: trivy image scan of $title" >&2
    failed=$((failed + 1))
    return
  fi
  # linux-libc-dev only ships the kernel's C headers for building software.
  # A container runs the host's kernel, so the kernel CVEs Trivy attaches to
  # this package (hundreds per Debian image) cannot be exploited through it.
  local filtered="$workdir/image-filtered.json"
  jq '.Results |= (. // [] | map(.Vulnerabilities |= (. // [] | map(select(.PkgName != "linux-libc-dev")))))' \
    "$report" > "$filtered" && report="$filtered"
  if ! import_report "$title" "$report" "$title"; then
    echo "FAILED: import of $title" >&2
    failed=$((failed + 1))
  fi
}

scan_host() {
  local report="$workdir/host.json"
  echo "== host packages"
  if ! trivy -v /:/hostroot:ro "$TRIVY_IMAGE" rootfs --quiet --format json \
      --scanners vuln --pkg-types os --severity "$severity" --timeout 10m \
      --skip-dirs /hostroot/var/lib/docker --skip-dirs /hostroot/proc \
      --skip-dirs /hostroot/sys --skip-dirs /hostroot/dev --skip-dirs /hostroot/run \
      --skip-dirs /hostroot/mnt --skip-dirs /hostroot/srv /hostroot > "$report"; then
    echo "FAILED: trivy rootfs scan" >&2
    failed=$((failed + 1))
    return
  fi
  # Every installed kernel is reported against its own CVEs, including old
  # ones kept as a fallback and the fixed one waiting for a reboot. Only the
  # running kernel is exposed, so keep just its findings. The fix for those is
  # a reboot, which weekly maintenance does.
  local running filtered="$workdir/host-filtered.json"
  running=$(uname -r)
  running=${running%.*}
  jq --arg run "$running" '
    .Results |= (. // [] | map(.Vulnerabilities |= (. // [] | map(select(
      (.PkgName | test("^kernel(-core|-modules(-core|-extra)?)?$") | not)
      or .InstalledVersion == $run)))))' "$report" > "$filtered"
  echo "kernel findings: kept those of the running kernel $running"
  report="$filtered"
  if ! import_report "host packages" "$report"; then
    echo "FAILED: import of host packages" >&2
    failed=$((failed + 1))
  fi
}

# Scan the image each container actually runs, by image ID: a tag may have
# moved on since the container was created, and that stale image is exactly
# what should be reported. The test title is the image reference, or the
# container name when docker only knows the image by ID (tag moved).
declare -A seen=()
# Listed up front, not through a process substitution: a failing docker (a
# remote daemon that is unreachable) must fail the run, not look like a host
# without containers. The compose project label is the SecObserve product.
if ! containers=$(docker ps --format '{{.Names}}\t{{.Image}}\t{{.Label "com.docker.compose.project"}}'); then
  echo "FAILED: cannot list containers" >&2
  exit 1
fi
# First pass: every product that runs each image, so an image shared by two
# projects (postgres, valkey) is scanned once and uploaded to both.
while IFS=$'\t' read -r name ref project; do
  [ -n "$name" ] || continue
  title="$ref"
  if [[ "$ref" =~ ^[0-9a-f]{12}$ ]]; then
    title="container $name"
  fi
  so_add_product "$title" "${project:-$so_system}"
done < <(sort <<< "$containers")
while IFS=$'\t' read -r name ref _project; do
  [ -n "$name" ] || continue
  image_id=$(docker inspect --format '{{.Image}}' "$name" 2>/dev/null </dev/null) || continue
  title="$ref"
  if [[ "$ref" =~ ^[0-9a-f]{12}$ ]]; then
    title="container $name"
  fi
  if [ -n "${seen[$title]:-}" ]; then
    continue
  fi
  seen[$title]=1
  # A container can outlive its image object (rebuilt local images whose old
  # image was removed): scan the current tag instead of failing, and skip
  # when there is no tag to fall back to.
  target="$image_id"
  if ! docker image inspect "$image_id" >/dev/null 2>&1 </dev/null; then
    if [[ "$ref" =~ ^[0-9a-f]{12}$ ]]; then
      echo "skipping $title: its image no longer exists" >&2
      continue
    fi
    echo "note: image of $title is gone, scanning current $ref instead" >&2
    target="$ref"
  fi
  scan_image "$title" "$target"
done < <(sort <<< "$containers")
if [ "$scan_host_packages" = true ]; then
  so_add_product "host packages" "$so_system"
  scan_host
fi

# Targets that were not scanned this run - an image that moved to a new tag, a
# removed container - keep their old test, and with it their findings, open
# forever. Close them. Every running container counts as still scanned (also
# one that was skipped or failed above), so a transient problem never hides a
# target's findings.
close_stale_tests() {
  local keep="$workdir/keep-titles.txt" empty="$workdir/empty.json" title
  : > "$keep"
  for title in "${!seen[@]}"; do
    printf '%s\n' "$title" >> "$keep"
  done
  if [ "$scan_host_packages" = true ]; then
    echo "host packages" >> "$keep"
  fi
  echo '{"SchemaVersion": 2, "Results": []}' > "$empty"
  if ! "$script_dir/dd-close-stale.sh" --product "$DOJO_PRODUCT" --engagement "$engagement" \
      --scan-type "Trivy Scan" --empty-report "$empty" --keep-file "$keep"; then
    echo "FAILED: closing tests of targets that are no longer scanned" >&2
    failed=$((failed + 1))
  fi
}
# SecObserve: same idea, per product of this host's group (so-close-stale.sh).
# Logged only, like every SecObserve step.
so_close_stale() {
  local empty="$workdir/empty.cdx.json"
  echo '{"bomFormat": "CycloneDX", "specVersion": "1.6", "version": 1, "components": [], "vulnerabilities": []}' > "$empty"
  "$script_dir/so-close-stale.sh" --group "$so_group" --prefix trivy- \
    --keep-file "$so_keep" --empty-report "$empty" \
    || echo "secobserve: resolving stale uploads failed (DefectDojo unaffected)" >&2
}
if [ "$dry_run" = false ]; then
  close_stale_tests
  [ -z "${SO_URL:-}" ] || so_close_stale
fi

if [ "$failed" -gt 0 ]; then
  echo "$failed target(s) failed" >&2
  exit 1
fi
echo "all targets scanned"
