FROM alpine:3.25

# One-shot batch job started by a systemd timer, not a long-running service:
# there is no steady state to probe.
#checkov:skip=CKV_DOCKER_2:One-shot container; a healthcheck has nothing to poll.

# Fixed uid: the host dirs it mounts (/state, /outbox) are chowned to it by
# hooks/post-deploy.sh.
ARG APP_UID=10001

RUN apk add --no-cache ca-certificates qpdf \
    && addgroup -g ${APP_UID} mailexport \
    && adduser -D -H -u ${APP_UID} -G mailexport mailexport

# Compiled statically and reproducibly with scripts/service-binary.sh; CI
# rebuilds it and fails when the committed file differs from the source.
COPY paperless-mail-export /usr/local/bin/paperless-mail-export

USER mailexport

ENTRYPOINT ["/usr/local/bin/paperless-mail-export"]
CMD ["--help"]
