#!/usr/bin/env bash
#
# prism-hardened - local end-to-end test harness.
#
# Loopback mode (default, no credentials needed) verifies:
#   1. the image builds and the container becomes healthy,
#   2. the destination banner is printed and parseable,
#   3. the ingress key is enforced (wrong key rejected, correct key
#      accepted, validator decisions visible in the logs),
#   4. the optional stats endpoint answers on 127.0.0.1 and refuses the
#      container's external interface,
#   5. a synthetic RTMP stream (ffmpeg) is accepted end-to-end.
#
# With YOUTUBE_STREAM_KEY set ("real sink mode"), the relay additionally
# pushes to YouTube; the harness then scans the relay logs for push errors.
#
# Requirements: docker, ffmpeg, bash. The CI workflow
# (.github/workflows/ci.yml) runs this script in loopback mode.
set -euo pipefail

IMAGE="${IMAGE:-prism-hardened:e2e}"
NAME="prism-e2e-$$"
PUB_HOST="127.0.0.1"
PUB_PORT="1935"
STATS_PORT="8080"
INGEST_KEY_VALUE="e2e-ingest-key"
DURATION="${DURATION:-4}"
BUILD=1

usage() {
    cat <<'USAGE'
Usage: tests/e2e.sh [--skip-build] [-h]

Options:
  --skip-build   use the image named by $IMAGE as-is (do not rebuild)
  -h, --help     show this help

Environment:
  IMAGE               image tag (default: prism-hardened:e2e)
  YOUTUBE_STREAM_KEY  real YouTube stream key -> also test the YouTube sink
  DURATION            synthetic stream length in seconds (default: 4)
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --skip-build) BUILD=0 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

log()  { echo "[e2e] $*"; }
fail() { echo "[e2e] FAIL: $*" >&2; exit 1; }

command -v docker >/dev/null 2>&1 || fail "docker is required but not found"
command -v ffmpeg >/dev/null 2>&1 || fail "ffmpeg is required but not found"

cd "$(dirname "$0")/.." || exit 1

cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

# refuse to collide with another container already publishing the ingest port
if docker ps --format '{{.Ports}}' | grep -q ":${PUB_PORT}->"; then
    fail "host port ${PUB_PORT} is already published by another container"
fi

# --- build ---------------------------------------------------------------------
if [ "$BUILD" -eq 1 ]; then
    log "building image ${IMAGE} ..."
    docker build -t "$IMAGE" .
fi

# --- start container -------------------------------------------------------------
run_args=(
    -d --name "$NAME"
    -p "127.0.0.1:${PUB_PORT}:${PUB_PORT}"
    -e "RTMP_STATS_PORT=${STATS_PORT}"
    -e "INGEST_KEY=${INGEST_KEY_VALUE}"
)
if [ -n "${YOUTUBE_STREAM_KEY:-}" ]; then
    run_args+=( -e "YOUTUBE_KEY=${YOUTUBE_STREAM_KEY}" )
    log "real sink mode: the relay will also push to YouTube"
else
    log "loopback mode: no platform credentials (set YOUTUBE_STREAM_KEY to test a real YouTube sink)"
fi
docker run "${run_args[@]}" "$IMAGE" >/dev/null

# --- wait until healthy ------------------------------------------------------------
healthy=0
for _ in {1..60}; do
    state="$(docker inspect -f '{{.State.Status}}' "$NAME" 2>/dev/null || echo missing)"
    if [ "$state" != running ]; then
        docker logs "$NAME" 2>&1 | tail -20 >&2
        fail "container stopped unexpectedly"
    fi
    if [ "$(docker inspect -f '{{.State.Health.Status}}' "$NAME" 2>/dev/null)" = healthy ]; then
        healthy=1
        break
    fi
    sleep 1
done
[ "$healthy" -eq 1 ] || fail "container did not become healthy within 60s"
log "container is healthy"

# --- parse the app path from the banner --------------------------------------------
banner="$(docker logs "$NAME" 2>&1)"
app_line="$(printf '%s\n' "$banner" | grep 'Your Stream Destination' | head -1 || true)"
[ -n "$app_line" ] || fail "destination banner not found in logs"
app="${app_line##*/}"
[ "$app" != "$app_line" ] || fail "could not parse app path from: $app_line"
log "app path: ${app}"

# --- stats endpoint: loopback yes, external interface no ---------------------------
docker exec "$NAME" curl -sf "http://127.0.0.1:${STATS_PORT}/stats" >/dev/null \
    || fail "stats endpoint did not answer on container loopback"
ext_ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$NAME")"
if docker exec "$NAME" bash -c "exec 3<>/dev/tcp/${ext_ip}/${STATS_PORT}" 2>/dev/null; then
    fail "stats endpoint answered on ${ext_ip} - it must be 127.0.0.1-only"
fi
log "stats endpoint OK (answers on 127.0.0.1:${STATS_PORT}, refuses ${ext_ip})"

# --- ingress key enforcement ---------------------------------------------------------
try_publish() { # try_publish <stream-key>  ->  ffmpeg's exit code
    local key="$1" rc=0
    ffmpeg -hide_banner -loglevel error -re \
        -f lavfi -i "testsrc=size=320x240:rate=15" \
        -f lavfi -i "anullsrc=r=44100:cl=mono" \
        -t "$DURATION" \
        -c:v libx264 -preset ultrafast -tune zerolatency -pix_fmt yuv420p \
        -c:a aac -b:a 64k -f flv \
        "rtmp://${PUB_HOST}:${PUB_PORT}/${app}/${key}" >/dev/null 2>&1 || rc=$?
    return "$rc"
}

log "publishing with a WRONG ingress key (must be rejected) ..."
if try_publish "totally-wrong-key"; then
    fail "relay accepted a publish with the wrong ingress key"
fi
log "wrong key rejected"

log "publishing with the CORRECT ingress key (must be accepted) ..."
if ! try_publish "$INGEST_KEY_VALUE"; then
    fail "relay rejected a publish with the correct ingress key"
fi
log "correct key accepted"

vlog="$(docker logs "$NAME" 2>&1)"
printf '%s\n' "$vlog" | grep -q 'publish check: key mismatch -> DENY' \
    || fail "validator did not log the denied attempt"
printf '%s\n' "$vlog" | grep -q 'publish check: key matches -> ACCEPT' \
    || fail "validator did not log the accepted publish"
log "validator logged DENY + ACCEPT"

# --- real sink mode: look for relay-side push problems -------------------------------
if [ -n "${YOUTUBE_STREAM_KEY:-}" ]; then
    sleep 3
    plog="$(docker logs "$NAME" 2>&1)"
    if printf '%s\n' "$plog" | grep -Ei '(push|relay).*(error|fail)' >/dev/null; then
        echo "[e2e] WARNING: push-related errors in relay logs:" >&2
        printf '%s\n' "$plog" | grep -Ei '(push|relay|error)' | tail -10 >&2
        fail "YouTube sink test reported relay-side push errors"
    fi
    log "no relay-side push errors - confirm the stream in YouTube Studio"
fi

log "ALL CHECKS PASSED"
