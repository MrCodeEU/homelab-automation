# rtuszik/photon-docker 2.5.0 (latest, unchanged since 2026-10-24) with
# Ubuntu's fixed libbrotli1 for CVE-2026-111497 (CISA KEV), homelab-automation
# #810. Drop this build once upstream publishes a rebuilt image: point the
# compose file back at the upstream digest. Bump the -ubuN tag suffix for a
# newer package rebuild.
FROM docker.io/rtuszik/photon-docker:2.5.0@sha256:c5babeb0ac396b485822036cf3c69e54fb6c79d699328a4e042e11bbd6f73f1a

ARG DEBIAN_FRONTEND=noninteractive
# The image runs as root on purpose: entrypoint.sh drops to the photon user
# with gosu after fixing ownership of the data volume.
# checkov:skip=CKV_DOCKER_3: upstream entrypoint drops privileges with gosu
RUN apt-get update \
    && apt-get -y install --only-upgrade --no-install-recommends libbrotli1 \
    && rm -rf /var/lib/apt/lists/*

# Same check as upstream; restated because a non-docker-format build drops
# the inherited one.
HEALTHCHECK --interval=30s --timeout=10s --start-period=240s --retries=3 \
    CMD curl -f http://localhost:2322/status || exit 1
