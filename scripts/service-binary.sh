#!/usr/bin/env bash
# Build and verify the statically linked Go binaries committed to this
# repository (listed in tools/binaries.txt). The build is reproducible:
# the same source and toolchain give the same bytes on any machine, so
# `check` can prove that every committed binary is exactly the build of
# the source next to it (docs/GO_BINARIES_PLAN.md).
#
#   service-binary.sh build <cmd>...   rebuild the binaries of these commands
#   service-binary.sh build-all        rebuild every listed binary
#   service-binary.sh check            rebuild into a temp dir and compare (CI)
#
# A new binary: add a line "<path> <cmd>" to tools/binaries.txt and run
# `build <cmd>`. A service binary also has a copy under
# openvox/modules/roles/files/services/; run `make sync-openvox-services`
# after building.
set -euo pipefail
export LC_ALL=C

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
list="$root/tools/binaries.txt"

# The exact toolchain from go.mod. A `toolchain` line alone is only a
# minimum: a newer local Go would build different bytes, so it is forced.
toolchain="$(awk '$1 == "toolchain" { print $2 }' "$root/tools/go.mod")"
if [ -z "$toolchain" ]; then
  echo "service-binary: tools/go.mod has no toolchain line" >&2
  exit 1
fi
export GOTOOLCHAIN="$toolchain"

# Flags that make the build reproducible: no cgo, no local paths, no debug
# data, and no VCS stamp (it would name the commit before the one that
# holds the binary, plus a "modified" flag).
go_build() { # <cmd> <output>
  (cd "$root/tools" && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
    go build -trimpath -buildvcs=false -ldflags '-s -w' -o "$2" "./cmd/$1")
}

entries() { grep -Ev '^[[:space:]]*(#|$)' "$list"; }

case "${1:-}" in
  build)
    shift
    [ $# -gt 0 ] || { echo "usage: $0 build <cmd>..." >&2; exit 2; }
    for cmd in "$@"; do
      found=0
      while read -r path c; do
        [ "$c" = "$cmd" ] || continue
        go_build "$cmd" "$root/$path"
        echo "built $path ($(sha256sum "$root/$path" | cut -c1-12))"
        found=1
      done < <(entries)
      [ "$found" = 1 ] || { echo "service-binary: $cmd is not in tools/binaries.txt" >&2; exit 2; }
    done
    ;;
  build-all)
    while read -r path cmd; do
      go_build "$cmd" "$root/$path"
      echo "built $path ($(sha256sum "$root/$path" | cut -c1-12))"
    done < <(entries)
    ;;
  check)
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    status=0
    declare -A listed=()
    while read -r path cmd; do
      listed[$path]=1
      if [ ! -f "$root/$path" ]; then
        echo "FAIL  $path is missing"; status=1; continue
      fi
      out="$tmp/${path//\//_}"
      if ! go_build "$cmd" "$out"; then
        echo "FAIL  $path: building $cmd failed"; status=1; continue
      fi
      if cmp -s "$out" "$root/$path"; then
        echo "OK    $path"
      else
        echo "FAIL  $path is not the build of tools/cmd/$cmd at this commit. Run: scripts/service-binary.sh build $cmd"
        status=1
      fi
    done < <(entries)
    # Every committed executable must be listed. The synced service copies
    # are compared with their source by `make sync-openvox-services`.
    while IFS= read -r -d '' f; do
      case "$f" in openvox/modules/roles/files/services/*) continue ;; esac
      [ -n "${listed[$f]:-}" ] && continue
      if head -c 4 "$root/$f" 2>/dev/null | grep -q $'^\x7fELF'; then
        echo "FAIL  $f is a committed binary that is not in tools/binaries.txt"
        status=1
      fi
    done < <(cd "$root" && git ls-files -z)
    exit $status
    ;;
  *)
    sed -n '2,15p' "$0"; exit 2 ;;
esac
