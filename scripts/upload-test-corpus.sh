#!/usr/bin/env bash
# Build a test corpus for the phone-upload test (docs/OPENCLOUD_UPLOAD_TEST.md)
# and write MANIFEST.tsv (sha256, size, name) next to it.
#
# Usage: scripts/upload-test-corpus.sh OUTDIR [--big]
#   --big  also writes one ~2.2 GB video (the multi-GB truncation case,
#          opencloud-eu/android#181). Takes a few minutes and 2.2 GB of disk.
#
# Every file has unique content (random noise or a unique seed), so the
# verifier can match files by hash even when an app renames them. Photos and
# videos carry distinct capture dates so the Photos app keeps them apart.
#
# Needs: magick (with HEIC), ffmpeg, exiftool, sha256sum.
set -euo pipefail

out="${1:?usage: $0 OUTDIR [--big]}"
big=false
[ "${2:-}" = "--big" ] && big=true

for t in magick ffmpeg exiftool sha256sum; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }
done
if [ -e "$out" ] && [ -n "$(ls -A "$out")" ]; then
  echo "$out exists and is not empty" >&2
  exit 1
fi
mkdir -p "$out/photos" "$out/files"

# Capture date for file number $1: one per day going back from 2026-06-01.
stamp() { date -u -d "2026-06-01 12:00:00 - $1 days" '+%Y:%m:%d %H:%M:%S'; }

# Photos: JPEG in several sizes (noise compresses badly, so 24 MP is ~15 MB).
sizes=(640x480 1280x960 2016x1512 3024x4032 4032x3024 6000x4000)
n=0
for i in $(seq 1 180); do
  n=$((n + 1))
  s=${sizes[$((i % ${#sizes[@]}))]}
  f="$out/photos/IMG_T$(printf %04d "$n").jpg"
  magick -size "$s" xc: -seed "$n" +noise Random -quality 92 "$f"
  exiftool -q -overwrite_original "-DateTimeOriginal=$(stamp "$n")" "-CreateDate=$(stamp "$n")" "$f"
done
# HEIC and PNG.
for i in $(seq 1 30); do
  n=$((n + 1))
  f="$out/photos/IMG_T$(printf %04d "$n").heic"
  magick -size 3024x4032 xc: -seed "$n" +noise Random -quality 80 "$f"
  exiftool -q -overwrite_original "-DateTimeOriginal=$(stamp "$n")" "$f" 2>/dev/null || true
done
for i in $(seq 1 10); do
  n=$((n + 1))
  magick -size 1920x1080 xc: -seed "$n" +noise Random "$out/photos/SCR_T$(printf %04d "$n").png"
done

# Videos: short to ~1 min, mp4 and mov, unique by seed in the noise source.
durations=(3 5 10 20 30 45 60)
for i in $(seq 1 21); do
  n=$((n + 1))
  d=${durations[$((i % ${#durations[@]}))]}
  ext=mp4
  [ $((i % 3)) -eq 0 ] && ext=mov
  ffmpeg -loglevel error -f lavfi -i "testsrc2=size=1920x1080:rate=30,noise=alls=20:allf=t+u:all_seed=${n}" \
    -t "$d" -c:v libx264 -preset veryfast -b:v 12M -pix_fmt yuv420p \
    -metadata "creation_time=$(date -u -d "2026-06-01 12:00:00 - $n days" '+%Y-%m-%dT%H:%M:%SZ')" \
    "$out/photos/VID_T$(printf %04d "$n").$ext"
done
if $big; then
  n=$((n + 1))
  # ~100 Mbit/s for 180 s, about 2.2 GB.
  ffmpeg -loglevel error -f lavfi -i "testsrc2=size=3840x2160:rate=30,noise=alls=30:allf=t+u:all_seed=${n}" \
    -t 180 -c:v libx264 -preset ultrafast -b:v 100M -maxrate 100M -bufsize 200M -pix_fmt yuv420p \
    "$out/photos/VID_T$(printf %04d "$n")_big.mp4"
fi

# Other files for manual upload: PDFs, office-like and odd extensions
# (opencloud-eu/android#84 appends .bin to unknown types), archives, text.
for i in $(seq 1 25); do
  n=$((n + 1))
  magick -size 1240x1754 xc:white -seed "$n" +noise Random -resize 50% "$out/files/Dokument_$(printf %04d "$n").pdf"
done
odd=(dbf jwlibrary xyz gpx kml bin dat)
for i in $(seq 1 21); do
  n=$((n + 1))
  ext=${odd[$((i % ${#odd[@]}))]}
  kb=$(( (i * 37 % 2000) + 1 ))
  head -c "$((kb * 1024))" /dev/urandom > "$out/files/data_$(printf %04d "$n").$ext"
done
for i in $(seq 1 10); do
  n=$((n + 1))
  head -c $((RANDOM * 64 + 1024)) /dev/urandom | base64 > "$out/files/notes_$(printf %04d "$n").txt"
done
for i in $(seq 1 5); do
  n=$((n + 1))
  tmp=$(mktemp -d)
  head -c $((RANDOM * 512 + 4096)) /dev/urandom > "$tmp/payload.bin"
  (cd "$tmp" && tar -czf - payload.bin) > "$out/files/archive_$(printf %04d "$n").tar.gz"
  rm -rf "$tmp"
done

# Manifest: sha256 <TAB> size <TAB> path relative to OUTDIR.
(cd "$out" && find photos files -type f -print0 | sort -z | while IFS= read -r -d '' f; do
  printf '%s\t%s\t%s\n' "$(sha256sum "$f" | cut -d' ' -f1)" "$(stat -c %s "$f")" "$f"
done) > "$out/MANIFEST.tsv"

count=$(wc -l < "$out/MANIFEST.tsv")
bytes=$(awk -F'\t' '{s += $2} END {print s}' "$out/MANIFEST.tsv")
echo "Wrote ${count} files ($((bytes / 1024 / 1024)) MiB) to ${out}, manifest ${out}/MANIFEST.tsv"
