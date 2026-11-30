# OpenCloud phone-upload test

Goal: find out whether the OpenCloud mobile apps upload more reliably and
faster than the Nextcloud apps, before OpenCloud takes over phone uploads
(and later more of Nextcloud). Two problems to fix:

1. iOS stops Nextcloud uploads in the background, and files go missing.
2. Upload speed.

Requirements: free/FOSS apps only, uploads work from anywhere (not only the
home network), the path through the VPS is fine.

## Setup

| What | Where |
|---|---|
| Server | OpenCloud 9.1.1 (stable channel) on nas, catalog entry `opencloud`, `services/opencloud/docker-compose.yml` |
| URL | https://files.mljr.eu (Caddy on mljr, over Ziti to nas, no Authelia) |
| Data | `/mnt/user/opencloud/uploader-test/` on nas, not backed up |
| Personal space of user `<name>` | `.../data/storage/users/users/<name>/` (PosixFS, plain files) |
| Apps | OpenCloud iOS 1.2.7+, Android 1.3.2+ |

Not part of this test: auto-media-sort. It can watch the personal-space
upload folder later through `extra_upload_dirs` (auto-media-sort#3). Before
that, OpenCloud needs `STORAGE_USERS_POSIX_WATCH_FS` or a rescan, so it
notices files that auto-media-sort moves away.

### First start

1. Deploy (PR merge, then the normal nuc apply).
2. Admin password, printed once by `opencloud init`:
   `ssh root@nas-ssh.ziti 'docker logs opencloud 2>&1 | grep -i -A2 "admin password"'`
3. Log in at https://files.mljr.eu as `admin`, change the password, create
   one test user per tester (for example `test-ios`, `test-android`).

### App settings

- iOS: give the app **full** photo library access (with partial access,
  auto-upload breaks: opencloud-eu/ios#14). Turn on photo auto-upload into
  one folder, for example `Photos`. If the app offers format options,
  upload originals: no HEIC-to-JPEG conversion and no video re-encoding,
  otherwise the hashes cannot match (converted files show as CHANGED).
- Android: auto-upload for the camera folder into `Photos`.
- Write down the app version, OS version and every upload setting.

## Test corpus

On the workstation:

```bash
scripts/upload-test-corpus.sh ~/upload-test/corpus          # ~300 files
scripts/upload-test-corpus.sh ~/upload-test/corpus --big    # plus one ~2.2 GB video
```

`photos/` holds JPEG (0.3 to 24 MP), HEIC, PNG, MP4 and MOV with distinct
capture dates. `files/` holds PDFs, text, archives and unusual extensions.
`MANIFEST.tsv` has the sha256 and size of every file.

Put the photos into the phone's photo library and the other files into
local storage, for example with LocalSend (FOSS, Linux to iOS/Android),
choosing "save to gallery" for media. On Android `adb push photos
/sdcard/DCIM/UploadTest/` works too. Check that the phone stored the files
unchanged: send one back and compare its sha256.

Also shoot on each phone: 5 photos, 2 videos and, on iOS, 2 Live Photos.
They are not in the manifest; they show up as EXTRA and are checked by eye
(does a Live Photo arrive with its video part? opencloud-eu/ios#33).

## Scenarios

Run each scenario on a clean folder (delete the folder in the web UI, then
empty the trash). After each run:

```bash
scripts/upload-test-verify.py ~/upload-test/corpus/MANIFEST.tsv --user test-ios --subdir Photos
```

It hashes the user's folder on nas over SSH (read-only) and reports OK,
RENAMED, DUPLICATE, CHANGED (re-encoded or truncated), MISSING and EXTRA,
plus the arrival window and MiB/s between the first and the last file.
Exit code 1 means something is MISSING or CHANGED.

1. **Volume.** Add the corpus to the photo library, open the app, let it
   run in the foreground. Then upload `files/` by hand (multi-select from
   the Files app / file manager) into a folder `Files`, and verify with
   `--subdir Files`.
2. **Background and lock.** Start the volume run, then switch to another
   app for 5 minutes; then start again and lock the phone for 10 minutes.
   Note whether uploads keep going, pause and resume when the app opens,
   or fail.
3. **Reboot.** Reboot the phone in the middle of a batch, unlock, open the
   app. Nothing may be lost and nothing uploaded twice (DUPLICATE).

Network: run each scenario on home Wi-Fi first. Then, without changing
SIM cards: the iPhone on the Android phone's hotspot (mobile data), and
the Android phone on its own mobile data. Both go through the internet
like the home Wi-Fi does (files.mljr.eu is always the VPS), but with a
different IP, more latency and a slower uplink. One extra run: switch
from Wi-Fi to the hotspot in the middle of a batch.

Baseline: the same corpus once through the Nextcloud app on the same phone,
so the speed numbers compare like with like. One difference stays: the
`opencloud` share is fastpool-only (SSD), Nextcloud's `cloud` share is on
the parity array. The network (VPS to home, ~180 Mbit/s) is the usual
limit, so this should not decide the result, but keep it in mind.

## What else to watch

- **CrowdSec.** Hotspot and family IPs are not in the home allowlist.
  `ssh root@mljr.ziti cscli decisions list` during and after each run. The
  allowlist ignores only preview 404s on files.mljr.eu.
- **Large files.** Uploads around 1 GB failed with 507/413 for others
  (opencloud-eu/ios#18). The 2.2 GB video checks the size limits along
  Caddy and Ziti, and Android's truncation bug (#181, CHANGED with
  "TRUNCATED?").
- **Unusual extensions.** Android appends `.bin` to unknown types
  (opencloud-eu/android#84), shown as RENAMED.
- **Thumbnails.** In the web UI, open the photo folder in the image view
  and check in the browser's network tab that previews are small JPEGs,
  not the full originals (the 8.0.1 bug; 9.0 rewrote the thumbnailer).

## Results

| Date | Device / app | Network | Scenario | OK | Missing | Changed | Dup | MiB/s | Notes |
|---|---|---|---|---|---|---|---|---|---|

## Teardown

Set `enabled: false` on the catalog entry (the container stops being
deployed), stop the containers on nas, delete
`/mnt/user/opencloud/uploader-test`.
