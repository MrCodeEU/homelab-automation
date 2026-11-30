#!/usr/bin/env python3
"""Compare a phone-upload test corpus with what reached OpenCloud on nas.

Usage:
  scripts/upload-test-verify.py MANIFEST.tsv --user NAME [--subdir PATH]
                                [--host root@nas-ssh.ziti] [--root DIR]

MANIFEST.tsv comes from scripts/upload-test-corpus.sh (sha256, size, path).
The script hashes every file under the user's personal space on nas over SSH
(read-only: find + sha256sum) and matches by content first, then by name:

  OK        same content, same file name
  RENAMED   same content, other name (app renamed it, e.g. .bin appended)
  CHANGED   a file with the same name stem, different content: re-encoded,
            or cut short (size below the expected size = truncated upload)
  MISSING   no file with this content or name on the server
  DUPLICATE the same content more than once on the server
  EXTRA     on the server but not in the manifest (photos taken on the
            phone, Live Photo video parts, leftovers from an earlier run)

Exit code 1 when anything is MISSING or CHANGED, else 0.
See docs/OPENCLOUD_UPLOAD_TEST.md.
"""

import argparse
import collections
import os
import shlex
import subprocess
import sys
import time

DEFAULT_ROOT = "/mnt/user/opencloud/uploader-test/data/storage/users/users"


def stem(name: str) -> str:
    base = os.path.basename(name).lower()
    if base.endswith(".bin"):
        base = base[:-4]
    return base.rsplit(".", 1)[0] if "." in base else base


def read_manifest(path):
    rows = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if not line:
                continue
            sha, size, name = line.split("\t", 2)
            rows.append((sha, int(size), name))
    return rows


def server_files(host, folder):
    # Hidden paths (PosixFS metadata) are skipped.
    # Output: sha256 \t size \t ctime \t path. ctime, not mtime: clients
    # send the original mtime (X-OC-Mtime) and the server applies it.
    remote = (
        f"cd {shlex.quote(folder)} && "
        "find . -type f ! -path '*/.*' -print0 | "
        "while IFS= read -r -d '' f; do "
        'printf "%s\\t%s\\t%s\\t%s\\n" "$(sha256sum "$f" | cut -d" " -f1)" "$(stat -c %s "$f")" "$(stat -c %Z "$f")" "${f#./}"; '
        "done"
    )
    res = subprocess.run(
        ["ssh", "-o", "BatchMode=yes", host, remote],
        capture_output=True, text=True, check=False,
    )
    if res.returncode != 0:
        sys.exit(f"ssh {host} failed ({res.returncode}): {res.stderr.strip()}")
    files, ctimes = [], {}
    for line in res.stdout.splitlines():
        sha, size, ctime, name = line.split("\t", 3)
        files.append((sha, int(size), name))
        ctimes[name] = int(ctime)
    return files, ctimes


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("manifest")
    ap.add_argument("--user", required=True, help="OpenCloud username (personal space folder)")
    ap.add_argument("--subdir", default="", help="only this folder inside the personal space")
    ap.add_argument("--host", default="root@nas-ssh.ziti")
    ap.add_argument("--root", default=DEFAULT_ROOT, help="PosixFS personal spaces root on the host")
    args = ap.parse_args()

    expected = read_manifest(args.manifest)
    folder = os.path.join(args.root, args.user, args.subdir)
    got, ctimes = server_files(args.host, folder)

    by_sha = collections.defaultdict(list)
    by_stem = collections.defaultdict(list)
    for sha, size, name in got:
        by_sha[sha].append((size, name))
        by_stem[stem(name)].append((sha, size, name))

    used = set()
    report = collections.defaultdict(list)
    for sha, size, name in expected:
        hits = by_sha.get(sha)
        if hits:
            for _, n in hits:
                used.add(n)
            if any(os.path.basename(n) == os.path.basename(name) for _, n in hits):
                report["OK"].append(name)
            else:
                report["RENAMED"].append(f"{name} -> {', '.join(n for _, n in hits)}")
            if len(hits) > 1:
                report["DUPLICATE"].append(f"{name}: {len(hits)} copies")
            continue
        same_name = [h for h in by_stem.get(stem(name), []) if h[2] not in used]
        if same_name:
            for _, s, n in same_name:
                used.add(n)
                note = "TRUNCATED?" if s < size else "re-encoded?"
                report["CHANGED"].append(f"{name}: expected {size} B, server {n} {s} B ({note})")
        else:
            report["MISSING"].append(f"{name} ({size} B)")

    extra = [(s, n) for _, s, n in got if n not in used]
    for s, n in sorted(extra, key=lambda x: x[1]):
        report["EXTRA"].append(f"{n} ({s} B)")

    print(f"server folder: {args.host}:{folder}")
    print(f"expected {len(expected)} files, server has {len(got)}")
    # Arrival window of the corpus files: ctime on the server.
    arrived = [(ctimes[n], s) for _, s, n in got if n in used]
    if arrived:
        first, last = min(t for t, _ in arrived), max(t for t, _ in arrived)
        mib = sum(s for _, s in arrived) / 1024 / 1024
        span = max(last - first, 1)
        print(
            f"arrival: {time.strftime('%H:%M:%S', time.localtime(first))} .. "
            f"{time.strftime('%H:%M:%S', time.localtime(last))} "
            f"({span} s, {mib:.0f} MiB, {mib / span:.1f} MiB/s between first and last file)"
        )
    for key in ("OK", "RENAMED", "DUPLICATE", "CHANGED", "MISSING", "EXTRA"):
        items = report.get(key, [])
        print(f"\n{key}: {len(items)}")
        if key != "OK":
            for item in items:
                print(f"  {item}")
    return 1 if report.get("MISSING") or report.get("CHANGED") else 0


if __name__ == "__main__":
    sys.exit(main())
