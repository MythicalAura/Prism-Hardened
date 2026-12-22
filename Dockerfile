# syntax=docker/dockerfile:1

# ---------------------------------------------------------------------------
# prism-hardened - self-hosted RTMP multistreaming relay
#
# Multi-stage build:
#   1. build           - compiles nginx + nginx-rtmp-module from source (bookworm)
#   2. validator-build - compiles the ingress-key validator (Go, static binary)
#   3. runtime         - minimal debian:bookworm-slim with only what the relay needs
#
# Source tarballs are version- and SHA256-pinned for reproducible builds.
# ---------------------------------------------------------------------------

ARG NGINX_VERSION=1.26.3
ARG NGINX_SHA256=69ee2b237744036e61d24b836668aad3040dda461fe6f570f1787eab570c75aa
ARG RTMP_MODULE_VERSION=1.2.2
ARG RTMP_MODULE_SHA256=07f19b7bffec5e357bb8820c63e5281debd45f5a2e6d46b1636d9202c3e09d78

# ------------------------------ build stage --------------------------------
FROM debian:bookworm-slim AS build

ARG NGINX_VERSION
ARG NGINX_SHA256
ARG RTMP_MODULE_VERSION
ARG RTMP_MODULE_SHA256

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        ca-certificates \
        gcc \
        libc6-dev \
        make \
        wget \
        zlib1g-dev \
        libpcre2-dev \
        libssl-dev && \
    rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    mkdir -p /tmp/build && cd /tmp/build; \
    wget -q "https://nginx.org/download/nginx-${NGINX_VERSION}.tar.gz"; \
    echo "${NGINX_SHA256}  nginx-${NGINX_VERSION}.tar.gz" | sha256sum -c -; \
    tar -xzf "nginx-${NGINX_VERSION}.tar.gz"; \
    wget -q -O nginx-rtmp-module.tar.gz "https://github.com/arut/nginx-rtmp-module/archive/refs/tags/v${RTMP_MODULE_VERSION}.tar.gz"; \
    echo "${RTMP_MODULE_SHA256}  nginx-rtmp-module.tar.gz" | sha256sum -c -; \
    tar -xzf nginx-rtmp-module.tar.gz; \
    cd "nginx-${NGINX_VERSION}"; \
    ./configure \
        --sbin-path=/usr/local/sbin/nginx \
        --conf-path=/etc/nginx/nginx.conf \
        --error-log-path=/var/log/nginx/error.log \
        --pid-path=/var/run/nginx/nginx.pid \
        --lock-path=/var/lock/nginx/nginx.lock \
        --http-log-path=/var/log/nginx/access.log \
        --http-client-body-temp-path=/tmp/nginx-client-body \
        --http-proxy-temp-path=/tmp/nginx-proxy-temp \
        --http-fastcgi-temp-path=/tmp/nginx-fastcgi-temp \
        --http-uwsgi-temp-path=/tmp/nginx-uwsgi-temp \
        --http-scgi-temp-path=/tmp/nginx-scgi-temp \
        --with-http_ssl_module \
        --with-threads \
        --add-module="/tmp/build/nginx-rtmp-module-${RTMP_MODULE_VERSION}"; \
    make -j "$(getconf _NPROCESSORS_ONLN)"; \
    make install; \
    rm -rf /tmp/build

# Differences from the old single-stage (bullseye) Dockerfile:
# - --with-ipv6 dropped: deprecated in nginx 1.26 (IPv6 is enabled by default).
# - CFLAGS="-Wno-error" dropped: not needed with bookworm's gcc 12.
# - Build toolchain stays in the builder stage; the runtime image is slim.

# --------------------------- validator build stage --------------------------
# Static Go binary that validates the RTMP ingress key. nginx calls it via the
# RTMP module's on_publish hook on every publish attempt (see entrypoint).
# Stdlib-only, CGO disabled -> static binary with no runtime dependencies.
# Image digest-pinned (golang 1.27-alpine, fetched 2026-12-22).
FROM golang:1.27-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS validator-build

WORKDIR /src
COPY ingest-validator/go.mod ingest-validator/main.go ./
RUN CGO_ENABLED=0 go build -trimpath -buildvcs=false -ldflags="-s -w" \
    -o /ingest-validator .

# ----------------------------- runtime stage -------------------------------
FROM debian:bookworm-slim

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        gettext-base \
        libpcre2-8-0 \
        libssl3 \
        stunnel4 \
        zlib1g && \
    rm -rf /var/lib/apt/lists/* && \
    mkdir -p /var/run/nginx /var/log/nginx /var/lock/nginx /tmp/nginx-client-body /etc/stunnel/conf.d && \
    ln -sf /dev/stdout /var/log/nginx/access.log && \
    ln -sf /dev/stderr /var/log/nginx/error.log

COPY --from=build /usr/local/sbin/nginx /usr/local/sbin/nginx
COPY --from=validator-build /ingest-validator /usr/local/bin/ingest-validator

COPY nginx/nginx.conf.template /etc/nginx/nginx.conf.template

# stunnel: RTMPS tunnels to Facebook (19350), Instagram (19351),
# Cloudflare (19352) and Kick (19353)
COPY stunnel/stunnel.conf /etc/stunnel/stunnel.conf
COPY stunnel/default-stunnel4 /etc/default/stunnel4
COPY stunnel/facebook.conf /etc/stunnel/conf.d/facebook.conf
COPY stunnel/instagram.conf /etc/stunnel/conf.d/instagram.conf
COPY stunnel/cloudflare.conf /etc/stunnel/conf.d/cloudflare.conf
COPY stunnel/kick.conf /etc/stunnel/conf.d/kick.conf

# Default ingest URLs. These are functional: docker-entrypoint.sh expands
# them when only the matching *_KEY is supplied at runtime. Platforms with
# no built-in default (TWITCH_URL, RTMP1_URL..RTMP3_URL) must be provided
# via the environment. Stream keys (*_KEY) are intentionally NOT declared
# here - pass them with `docker run -e` or --env-file at runtime.
ENV YOUTUBE_URL=rtmp://a.rtmp.youtube.com/live2/ \
    FACEBOOK_URL=rtmp://127.0.0.1:19350/rtmp/ \
    INSTAGRAM_URL=rtmp://127.0.0.1:19351/rtmp/ \
    CLOUDFLARE_URL=rtmp://127.0.0.1:19352/live/ \
    TROVO_URL=rtmp://livepush.trovo.live/live/ \
    KICK_URL=rtmp://127.0.0.1:19353/kick/

# nginx RTMP chunk size in bytes (template: chunk_size ${RTMP_CHUNK_SIZE}).
# Override at runtime with -e RTMP_CHUNK_SIZE=<bytes>; the entrypoint also
# applies this default if the variable is unset or empty.
ENV RTMP_CHUNK_SIZE=4096

# Ingress-key validator listen port (localhost-only inside the container).
# The validator only runs when INGEST_KEY is set at runtime; see README.
ENV INGEST_VALIDATOR_PORT=8082

COPY docker-entrypoint.sh /docker-entrypoint.sh
RUN chmod +x /docker-entrypoint.sh

EXPOSE 1935

# Liveness probe: TCP connect to the RTMP listener (this config has no
# HTTP server block, so an HTTP check is not possible).
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD ["/bin/bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/1935"]

ENTRYPOINT ["/docker-entrypoint.sh"]
CMD ["nginx", "-g", "daemon off;"]
