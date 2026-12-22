#!/usr/bin/env bash
# Scans the public hostnames from the services catalog with Nuclei, from this
# host's connection, and uploads the report into SecObserve (see so-import.sh).
# nuc reaches mljr's Caddy over the internet like any outside client, so this
# is the "what does the internet see" view; a scan over the tailnet would be
# a different vantage point.
#
# Nuclei runs from its official pinned container. Templates are refreshed
# first (into a named volume) so a CVE template published today is used
# tonight. Out-of-band (interactsh) checks are off, so nothing is sent to
# third-party servers, and DoS/fuzzing/intrusive templates are excluded. The
# source IP is allowlisted in CrowdSec (mljr-local-allowlist.yaml), so the
# scan is not banned; it also means this scan does not exercise CrowdSec's
# blocking.
#
# The rate is kept low (50 requests/s): at 300/s the 2026-11-24 run pushed
# mljr to load 11, Authelia timed out and the Ziti routers lost the
# controller for minutes. 100/s still held mljr (6 cores) at load 9-11 for
# the whole run, and near its end the nuc router missed controller
# heartbeats: ~3 minutes of "no online terminators", every nuc vhost 502
# (2026-12-17 to 12-22, the nightly ziti-controller error spikes). Default-login templates stay in; Authelia only
# accepts its session cookie, so their basic-auth guesses cannot ban anyone.
#
# Usage: nuclei-scan.sh [--dry-run]    (dry run: scan and summarise, no upload)
# Env:   NUCLEI_IMAGE   pinned Nuclei container image (required)
#        NUCLEI_TARGETS file with one URL per line (required)
#        SO_PRODUCT     SecObserve product for the external view (required),
#                       in the product group "external"
#        SO_URL         SecObserve (required without --dry-run, see so-lib.sh)
#        NUCLEI_SEVERITY default medium,high,critical
set -uo pipefail

dry_run=false
if [ "${1:-}" = "--dry-run" ]; then
  dry_run=true
fi

: "${NUCLEI_IMAGE:?NUCLEI_IMAGE is required}"
: "${NUCLEI_TARGETS:?NUCLEI_TARGETS is required}"
: "${SO_PRODUCT:?SO_PRODUCT is required}"
if [ "$dry_run" = false ]; then
  : "${SO_URL:?SO_URL is required}"
fi
severity="${NUCLEI_SEVERITY:-medium,high,critical}"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
workdir=$(mktemp -d)
trap 'rm -rf "$workdir"' EXIT
# One SecObserve login per run (so-import.sh: logins are rate-limited).
export SO_JWT_FILE="$workdir/so-jwt"

if [ ! -s "$NUCLEI_TARGETS" ]; then
  echo "FAILED: no targets in $NUCLEI_TARGETS" >&2
  exit 1
fi
cp "$NUCLEI_TARGETS" "$workdir/targets.txt"

nuclei() {
  # --log-driver none: the scripts capture stdout themselves. With the default
  # json-file driver the whole JSON report also landed in Docker's log, Alloy
  # shipped it to Loki, and words like "thiserror" in CVE text became error
  # signatures on a random container name (dreamy_goldberg, funny_clarke).
  # homelab.logs=none: Alloy skips the container instead of retrying to read
  # a log the none driver cannot serve (~120 errors per run).
  docker run --rm --log-driver none --label homelab.logs=none --security-opt label=disable \
    -v nuclei-data:/root \
    -v "$workdir":/work \
    "$NUCLEI_IMAGE" "$@"
}

echo "== updating templates"
if ! nuclei -update-templates; then
  echo "FAILED: nuclei template update (scanning with the templates already present)" >&2
  update_failed=true
fi

echo "== scanning $(wc -l < "$workdir/targets.txt") targets"
if ! nuclei -list /work/targets.txt -severity "$severity" \
    -exclude-tags dos,fuzz,intrusive -no-interactsh -disable-update-check \
    -rate-limit 50 -concurrency 25 -bulk-size 25 -timeout 10 -retries 1 \
    -jsonl -silent -output /work/report.jsonl; then
  echo "FAILED: nuclei scan" >&2
  exit 1
fi
touch "$workdir/report.jsonl"

findings=$(wc -l < "$workdir/report.jsonl")
echo "== $findings findings"
if [ "$dry_run" = true ]; then
  jq -r '"\(.info.severity)\t\(.["template-id"])\t\(.["matched-at"])"' "$workdir/report.jsonl"
  exit 0
fi

# Converted to SecObserve's own format (its SARIF import reads nothing from
# Nuclei's SARIF). An empty report is uploaded on purpose: it resolves the
# findings that no longer appear, which is how a fixed issue gets closed.
if ! jq -s -f "$script_dir/nuclei2so.jq" "$workdir/report.jsonl" > "$workdir/report.so.json"; then
  echo "FAILED: converting the Nuclei report" >&2
  exit 1
fi
if ! "$script_dir/so-import.sh" --file "$workdir/report.so.json" --product "$SO_PRODUCT" \
    --product-group external --upload-name nuclei.json; then
  echo "FAILED: upload into SecObserve" >&2
  exit 1
fi
[ "${update_failed:-false}" = true ] && exit 1
exit 0
