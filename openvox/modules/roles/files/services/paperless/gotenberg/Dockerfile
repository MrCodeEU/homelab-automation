# Gotenberg 8.40.0 with Debian's security update of Chromium.
#
# Why: the Chromium in 8.40.0 (156.0.8078.79) has CVE-2026-125350, which is
# on the CISA KEV list. Gotenberg 8 is finished (8.40.0 is its last release)
# and paperless-ngx does not support Gotenberg 9 yet (it dropped
# /forms/pdfengines/merge, renovate.json). Debian trixie-security has the
# fixed Chromium, so only that package is upgraded; the rest of the image is
# upstream's. Drop this build once paperless supports Gotenberg 9.
#
# Rebuilt when the tag in docker-compose.yml changes (pull_policy: missing);
# bump the tag's -debN suffix to pick up a newer Chromium.
FROM docker.io/gotenberg/gotenberg:8.40.0@sha256:53073e798c8ef39ea2187e44cb67bab77894ea2509100b94c4fe3b461f7b2996

USER root
RUN export DEBIAN_FRONTEND=noninteractive \
    && apt-get update \
    && apt-get install -y --only-upgrade --no-install-recommends chromium chromium-common \
    && rm -rf /var/lib/apt/lists/* \
    && chromium --version
USER gotenberg

# Gotenberg's own health route; lets compose and Checkov see a healthy state.
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD curl -fsS http://127.0.0.1:3000/health || exit 1
