#!/bin/bash
#
# prism-hardened - container entrypoint
#
# Responsibilities:
#   1. Best-effort public IP lookup + random application path generation.
#   2. Fail-fast validation of destination environment variables.
#   3. Render /etc/nginx/nginx.conf from /etc/nginx/nginx.conf.template
#      (sed replaces per-platform markers, envsubst expands variables).
#   4. Generate the optional localhost-only RTMP stats endpoint config.
#   5. Start the optional ingress-key validator (INGEST_KEY).
#   6. Start stunnel, then exec the container CMD (nginx).

set -e

die() {
    echo "ERROR: $*" >&2
    exit 1
}

# --- 1. public IP + application path -----------------------------------------

SERVER_IP=$(
    curl -sf https://1.1.1.1/cdn-cgi/trace | grep -oP 'ip=\K.*' 2>/dev/null || \
    curl -sf https://checkip.amazonaws.com 2>/dev/null || \
    echo "unknown-ip"
)

STREAM_APP=$(head /dev/urandom | tr -dc A-Za-z0-9 | head -c12)
export STREAM_APP

# --- 2. fail-fast validation ---------------------------------------------------

# Destination registry: <template-marker>|<key env var>|<url env var>|<label>
DESTINATIONS=(
    "youtube|YOUTUBE_KEY|YOUTUBE_URL|Youtube"
    "facebook|FACEBOOK_KEY|FACEBOOK_URL|Facebook"
    "instagram|INSTAGRAM_KEY|INSTAGRAM_URL|Instagram"
    "cloudflare|CLOUDFLARE_KEY|CLOUDFLARE_URL|Cloudflare"
    "twitch|TWITCH_KEY|TWITCH_URL|Twitch"
    "rtmp1|RTMP1_KEY|RTMP1_URL|Rtmp1"
    "rtmp2|RTMP2_KEY|RTMP2_URL|Rtmp2"
    "rtmp3|RTMP3_KEY|RTMP3_URL|Rtmp3"
    "trovo|TROVO_KEY|TROVO_URL|Trovo"
    "kick|KICK_KEY|KICK_URL|Kick"
)

ACTIVE=0
for dest in "${DESTINATIONS[@]}"; do
    IFS='|' read -r marker key_var url_var label <<< "$dest"
    key="${!key_var}"
    url="${!url_var}"
    if [ -n "$key" ]; then
        if [ -z "$url" ]; then
            die "$label: $key_var is set but $url_var is empty. Provide $url_var (find your ingest server in the platform dashboard) or unset $key_var."
        fi
        case "$url" in
            rtmp://*|rtmps://*) ;;
            *) die "$label: $url_var is '$url' - must start with rtmp:// or rtmps://." ;;
        esac
        ACTIVE=$((ACTIVE + 1))
    fi
done

# RTMP chunk size: default to 4096 bytes when unset/empty; must be numeric.
export RTMP_CHUNK_SIZE="${RTMP_CHUNK_SIZE:-4096}"
if ! [[ "${RTMP_CHUNK_SIZE}" =~ ^[0-9]+$ ]]; then
    die "RTMP_CHUNK_SIZE is '${RTMP_CHUNK_SIZE}' - must be a positive integer (bytes)."
fi

# Stats endpoint (optional): must be a valid port when set.
if [ -n "${RTMP_STATS_PORT}" ]; then
    if ! [[ "${RTMP_STATS_PORT}" =~ ^[0-9]+$ ]] \
        || [ "${RTMP_STATS_PORT}" -lt 1 ] || [ "${RTMP_STATS_PORT}" -gt 65535 ]; then
        die "RTMP_STATS_PORT is '${RTMP_STATS_PORT}' - must be a port number between 1 and 65535."
    fi
fi

# Ingress-key validator port: default 8082, must be a valid port, and must not
# collide with the stats endpoint when both are in use.
export INGEST_VALIDATOR_PORT="${INGEST_VALIDATOR_PORT:-8082}"
if ! [[ "${INGEST_VALIDATOR_PORT}" =~ ^[0-9]+$ ]] \
    || [ "${INGEST_VALIDATOR_PORT}" -lt 1 ] || [ "${INGEST_VALIDATOR_PORT}" -gt 65535 ]; then
    die "INGEST_VALIDATOR_PORT is '${INGEST_VALIDATOR_PORT}' - must be a port number between 1 and 65535."
fi
if [ -n "${RTMP_STATS_PORT}" ] && [ "${RTMP_STATS_PORT}" = "${INGEST_VALIDATOR_PORT}" ]; then
    die "RTMP_STATS_PORT and INGEST_VALIDATOR_PORT are both set to ${RTMP_STATS_PORT} - pick different ports."
fi

# --- 3. banner ------------------------------------------------------------------

if [ -n "${INGEST_KEY}" ]; then
    # Never print the key itself - only that one is required.
    KEY_NOTE="# Your Stream Key: REQUIRED - it must equal INGEST_KEY"
else
    KEY_NOTE="# Your Stream Key Does Not Matter"
fi

echo "# ======================================
# ======================================
# Your Stream Destination: rtmp://$SERVER_IP/$STREAM_APP
# ======================================
${KEY_NOTE}
# ======================================" >&2

# --- 4. render nginx config ------------------------------------------------------

NGINX_TEMPLATE=/etc/nginx/nginx.conf.template
NGINX_CONF=/etc/nginx/nginx.conf

for dest in "${DESTINATIONS[@]}"; do
    IFS='|' read -r marker key_var url_var label <<< "$dest"
    key="${!key_var}"
    if [ -n "$key" ]; then
        echo "$label activate."
        sed -i "s|#${marker}|push ${!url_var}\${${key_var}};|g" "$NGINX_TEMPLATE"
    else
        sed -i "s|#${marker}| |g" "$NGINX_TEMPLATE"
    fi
done

if [ "$ACTIVE" -eq 0 ]; then
    echo "Start local server. (no destinations configured)"
fi

# Ingress-key auth: wire on_publish to the local validator when INGEST_KEY is
# set; otherwise leave a comment. The key itself never enters the nginx config
# - the validator holds it and nginx only forwards the publish event to it.
if [ -n "${INGEST_KEY}" ]; then
    echo "Ingress-key validation active: on_publish -> http://127.0.0.1:${INGEST_VALIDATOR_PORT}/validate"
    sed -i "s|#ingest_auth|on_publish http://127.0.0.1:${INGEST_VALIDATOR_PORT}/validate;|g" "$NGINX_TEMPLATE"
else
    sed -i "s|#ingest_auth|# ingress-key validation disabled (set INGEST_KEY to enable)|g" "$NGINX_TEMPLATE"
fi

# Always render from the template: this expands ${STREAM_APP} (and the
# ingest URLs/keys inserted above) regardless of whether any destination
# is configured.
envsubst < "$NGINX_TEMPLATE" > "$NGINX_CONF"

if [ -n "${DEBUG}" ]; then
    cat "$NGINX_CONF"
fi

# --- 5. optional localhost-only RTMP stats ---------------------------------------

STATS_CONF=/etc/nginx/stats.conf
if [ -n "${RTMP_STATS_PORT}" ]; then
    cat > "$STATS_CONF" <<EOF
# Generated by docker-entrypoint.sh - localhost-only RTMP stats endpoint.
# Bound to 127.0.0.1 inside the container; query it with e.g.:
#   docker exec <container> curl -s http://127.0.0.1:${RTMP_STATS_PORT}/stats
http {
    server {
        listen 127.0.0.1:${RTMP_STATS_PORT};
        location /stats {
            rtmp_stat all;
        }
    }
}
EOF
else
    echo "# RTMP stats disabled: set RTMP_STATS_PORT to enable (binds to 127.0.0.1 only)." > "$STATS_CONF"
fi

# --- 6. optional ingress-key validator --------------------------------------------

if [ -n "${INGEST_KEY}" ]; then
    echo "Starting ingress-key validator on 127.0.0.1:${INGEST_VALIDATOR_PORT}."
    (
        while :; do
            # Drop privileges where possible: the validator only binds a high
            # port on localhost and needs nothing else. "|| true" keeps the
            # restart loop alive under "set -e" when the validator exits.
            if command -v setpriv >/dev/null 2>&1; then
                setpriv --reuid=65534 --regid=65534 --clear-groups \
                    /usr/local/bin/ingest-validator || true
            else
                /usr/local/bin/ingest-validator || true
            fi
            echo "WARNING: ingest-validator exited; restarting in 1s." >&2
            sleep 1
        done
    ) &
fi

# --- 7. start tunnels + nginx -----------------------------------------------------

stunnel4

exec "$@"
