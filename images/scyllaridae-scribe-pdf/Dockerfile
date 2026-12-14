FROM scyllaridae
WORKDIR /app
# renovate: datasource=repology depName=alpine_3_24/poppler-utils
ARG POPPLER_VERSION=25.12.0-r1
RUN apk add --no-cache poppler-utils="${POPPLER_VERSION}"
COPY --link rootfs /
