#!/usr/bin/env bash
# Scans the public hostnames from the services catalog with Nuclei, from this
# host's connection, and imports the report into DefectDojo (see dd-import.sh).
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
# The rate is kept low (100 requests/s): at 300/s the 2026-11-24 run pushed
# mljr to load 11, Authelia timed out and the Ziti routers lost the
# controller for minutes. Default-login templates stay in; Authelia only
# accepts its session cookie, so their basic-auth guesses cannot ban anyone.
#
# Usage: nuclei-scan.sh [--dry-run]    (dry run: scan and summarise, no import)
# Env:   NUCLEI_IMAGE   pinned Nuclei container image (required)
#        NUCLEI_TARGETS file with one URL per line (required)
#        DOJO_PRODUCT   DefectDojo product for the external view (required)
#        NUCLEI_SEVERITY default medium,high,critical
#        SO_URL         also upload the report into SecObserve (trial, so-import.sh)
set -uo pipefail

dry_run=false
if [ "${1:-}" = "--dry-run" ]; then
  dry_run=true
fi

: "${NUCLEI_IMAGE:?NUCLEI_IMAGE is required}"
: "${NUCLEI_TARGETS:?NUCLEI_TARGETS is required}"
: "${DOJO_PRODUCT:?DOJO_PRODUCT is required}"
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
    -rate-limit 100 -concurrency 25 -bulk-size 25 -timeout 10 -retries 1 \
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

# An empty report is imported on purpose: reimport closes findings that no
# longer appear, which is how a fixed issue gets resolved.
if ! "$script_dir/dd-import.sh" --scan-type "Nuclei Scan" --file "$workdir/report.jsonl" \
    --product "$DOJO_PRODUCT" --engagement nuclei-nightly \
    --test-title "public hostnames from $(hostname -s)"; then
  echo "FAILED: import into DefectDojo" >&2
  exit 1
fi

# SecObserve trial (so-import.sh): converted to SecObserve's own format,
# empty reports included (they resolve what is gone). Logged only.
if [ -n "${SO_URL:-}" ]; then
  if jq -s -f "$script_dir/nuclei2so.jq" "$workdir/report.jsonl" > "$workdir/report.so.json"; then
    "$script_dir/so-import.sh" --file "$workdir/report.so.json" --product "$DOJO_PRODUCT" \
      --product-group external --upload-name nuclei.json \
      || echo "secobserve: import failed (DefectDojo import unaffected)" >&2
  else
    echo "secobserve: converting the Nuclei report failed" >&2
  fi
fi
[ "${update_failed:-false}" = true ] && exit 1
exit 0
