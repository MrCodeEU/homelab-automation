#!/usr/bin/env bash
# Build a test corpus for the phone-upload test (docs/OPENCLOUD_UPLOAD_TEST.md)
# and write MANIFEST.tsv (sha256, size, name) next to it.
#
# Usage: scripts/upload-test-corpus.sh OUTDIR [--small] [--big]
#   (default) ~300 files, ~1.6 GB: the full volume run on Wi-Fi.
#   --small   ~60 files, ~150 MB: hotspot and mobile-data runs.
#   --big     adds one ~2.2 GB video (multi-GB truncation,
#             opencloud-eu/android#181). Takes a few minutes.
#
# Build a NEW corpus for every run. If auto-upload is tested, build it AFTER
# switching auto-upload on in the
# app. Both apps only pick up media newer than a saved timestamp: iOS keeps
# the creation date of the last uploaded asset and skips anything older,
# Android skips files modified before its last sync. So capture dates here
# start just after "now", and each run gets its own name prefix and content
# seed (a re-run never collides with an earlier one by name or hash).
#
# Needs: magick (with HEIC), ffmpeg, exiftool, sha256sum.
set -euo pipefail

out="${1:?usage: $0 OUTDIR [--small] [--big]}"
shift
small=false
big=false
for a in "$@"; do
  case "$a" in
    --small) small=true ;;
    --big) big=true ;;
    *) echo "unknown option: $a" >&2; exit 1 ;;
  esac
done

for t in magick ffmpeg exiftool sha256sum; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 1; }
done
if [ -e "$out" ] && [ -n "$(ls -A "$out")" ]; then
  echo "$out exists and is not empty" >&2
  exit 1
fi
mkdir -p "$out/photos" "$out/files"

# Counts: full, or about a fifth with --small.
if $small; then
  n_jpg=36 n_heic=6 n_png=2 n_vid=4 n_pdf=5 n_odd=7 n_txt=2 n_tar=1
else
  n_jpg=180 n_heic=30 n_png=10 n_vid=21 n_pdf=25 n_odd=21 n_txt=10 n_tar=5
fi

run=$(date +%m%d%H%M)                 # name prefix, e.g. IMG_11302015_0001.jpg
seed_base=$(( $(date +%s) % 1000000 * 1000 ))
t0=$(( $(date +%s) + 60 ))            # capture dates: t0 + n seconds

stamp() { date -d "@$((t0 + $1))" '+%Y:%m:%d %H:%M:%S'; }
iso() { date -u -d "@$((t0 + $1))" '+%Y-%m-%dT%H:%M:%SZ'; }
name() { printf '%s_%s_%04d' "$1" "$run" "$2"; }

# Photos: gradient plus noise, about the size of real phone JPEGs
# (12 MP is ~3.4 MB).
sizes=(1280x960 2016x1512 3024x4032 4032x3024 4032x3024 6000x4000)
n=0
for i in $(seq 1 "$n_jpg"); do
  n=$((n + 1))
  s=${sizes[$((i % ${#sizes[@]}))]}
  f="$out/photos/$(name IMG "$n").jpg"
  magick -size "$s" -seed "$((seed_base + n))" gradient:blue-orange -attenuate 0.3 +noise Gaussian -quality 90 "$f"
  exiftool -q -overwrite_original "-DateTimeOriginal=$(stamp "$n")" "-CreateDate=$(stamp "$n")" "$f"
done
for i in $(seq 1 "$n_heic"); do
  n=$((n + 1))
  f="$out/photos/$(name IMG "$n").heic"
  magick -size 3024x4032 -seed "$((seed_base + n))" gradient:teal-purple -attenuate 0.1 +noise Gaussian -quality 70 "$f"
  exiftool -q -overwrite_original "-DateTimeOriginal=$(stamp "$n")" "$f" 2>/dev/null || true
done
for i in $(seq 1 "$n_png"); do
  n=$((n + 1))
  magick -size 1170x2532 -seed "$((seed_base + n))" gradient:white-gray -attenuate 0.2 +noise Gaussian "$out/photos/$(name SCR "$n").png"
done

# Videos: 3 s to 1 min at 1080p/8 Mbit (like a phone), mp4 and mov.
durations=(3 5 10 20 30 45 60)
for i in $(seq 1 "$n_vid"); do
  n=$((n + 1))
  d=${durations[$((i % ${#durations[@]}))]}
  ext=mp4
  [ $((i % 3)) -eq 0 ] && ext=mov
  ffmpeg -loglevel error -f lavfi -i "testsrc2=size=1920x1080:rate=30,noise=alls=20:allf=t+u:all_seed=$((seed_base + n))" \
    -t "$d" -c:v libx264 -preset veryfast -b:v 8M -pix_fmt yuv420p \
    -metadata "creation_time=$(iso "$n")" "$out/photos/$(name VID "$n").$ext"
done
if $big; then
  n=$((n + 1))
  # ~100 Mbit/s for 180 s, about 2.2 GB.
  ffmpeg -loglevel error -f lavfi -i "testsrc2=size=3840x2160:rate=30,noise=alls=30:allf=t+u:all_seed=$((seed_base + n))" \
    -t 180 -c:v libx264 -preset ultrafast -b:v 100M -maxrate 100M -bufsize 200M -pix_fmt yuv420p \
    -metadata "creation_time=$(iso "$n")" "$out/photos/$(name VID "$n")_big.mp4"
fi

# Other files for manual upload: PDFs, unusual extensions
# (opencloud-eu/android#84 appends .bin to unknown types), text, archives.
for i in $(seq 1 "$n_pdf"); do
  n=$((n + 1))
  magick -size 1240x1754 -seed "$((seed_base + n))" xc:white -attenuate 0.5 +noise Gaussian "$out/files/$(name Dokument "$n").pdf"
done
odd=(dbf jwlibrary xyz gpx kml bin dat)
for i in $(seq 1 "$n_odd"); do
  n=$((n + 1))
  ext=${odd[$((i % ${#odd[@]}))]}
  kb=$(( (i * 37 % 2000) + 1 ))
  head -c "$((kb * 1024))" /dev/urandom > "$out/files/$(name data "$n").$ext"
done
for i in $(seq 1 "$n_txt"); do
  n=$((n + 1))
  head -c $((RANDOM * 64 + 1024)) /dev/urandom | base64 > "$out/files/$(name notes "$n").txt"
done
for i in $(seq 1 "$n_tar"); do
  n=$((n + 1))
  tmp=$(mktemp -d)
  head -c $((RANDOM * 512 + 4096)) /dev/urandom > "$tmp/payload.bin"
  (cd "$tmp" && tar -czf - payload.bin) > "$out/files/$(name archive "$n").tar.gz"
  rm -rf "$tmp"
done

# Manifest: sha256 <TAB> size <TAB> path relative to OUTDIR.
(cd "$out" && find photos files -type f -print0 | sort -z | while IFS= read -r -d '' f; do
  printf '%s\t%s\t%s\n' "$(sha256sum "$f" | cut -d' ' -f1)" "$(stat -c %s "$f")" "$f"
done) > "$out/MANIFEST.tsv"

count=$(wc -l < "$out/MANIFEST.tsv")
bytes=$(awk -F'\t' '{s += $2} END {print s}' "$out/MANIFEST.tsv")
echo "Run ${run}: ${count} files ($((bytes / 1024 / 1024)) MiB) in ${out}, manifest ${out}/MANIFEST.tsv"
echo "Capture dates start $(stamp 0) (the run sits at the top of the photo library)."
