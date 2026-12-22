# Prism Hardened

A self-hosted multistreaming relay: stream once from OBS (or any RTMP software) to your own server, and it rebroadcasts to every platform you configure — Twitch, YouTube, Kick, Trovo, Facebook, Instagram, Cloudflare, and up to three custom RTMP destinations.

This repository is a personal, hardened derivative of [Prism](https://github.com/MorrowShore/Prism). It is not affiliated with or endorsed by the original project.

## How it works

- A Docker container runs nginx with the RTMP module, listening on port 1935.
- On startup, a random application path is generated; your stream destination is printed in the container logs.
- stunnel handles the RTMPS destinations (Facebook, Instagram, Cloudflare, Kick).
- Every destination you configure via environment variables becomes a `push` target: your single incoming stream is relayed to all of them.

## Requirements

- Any Linux host with Docker (a cheap VPS is enough; ~2 vCPU / 2 GB RAM comfortably handles 1080p60 to several destinations).
- Outbound access to your streaming platforms from the host.

## Setup

1. Get this repository onto your server and build the image:

```bash
git clone https://github.com/MythicalAura/Prism-Hardened && cd Prism-Hardened
docker build -t prism-hardened .
```

2. Start the container with one `-e` line per destination. **Remove the lines for platforms you don't use.**

```bash
docker run -d -p 1935:1935 --name prism-hardened \
  --restart unless-stopped \
  -e YOUTUBE_KEY="your-youtube-stream-key" \
  -e TWITCH_URL="rtmp://your-region.contribute.live-video.net/app/" \
  -e TWITCH_KEY="live_your-twitch-stream-key" \
  -e KICK_KEY="sk_your-kick-stream-key" \
  prism-hardened
```

Tip: to keep secrets out of your shell history, put the `-e` lines in an `--env-file` instead.

3. Read your stream destination from the logs:

```bash
docker logs prism-hardened
```

```
======================================
Your Stream Destination: rtmp://123.123.123.123/eeKZWH4iDPyo
======================================
Your Stream Key Does Not Matter
======================================
```

4. In OBS → Settings → Stream: Service `Custom...`, Server = the destination from the logs. Stream Key: anything — **unless** you set `INGEST_KEY` (see the table below), in which case it must equal that value.

5. Start streaming. Test with one or two destinations first.

## Environment variables

| Variable | Purpose | Notes |
|---|---|---|
| `YOUTUBE_KEY` | YouTube stream key | URL built in (`rtmp://a.rtmp.youtube.com/live2/`) |
| `FACEBOOK_KEY` | Facebook live key | Via stunnel, port 19350 |
| `INSTAGRAM_KEY` | Instagram live key | Via stunnel, port 19351 |
| `CLOUDFLARE_KEY` | Cloudflare stream key | Via stunnel, port 19352 |
| `KICK_KEY` | Kick stream key | Via stunnel, port 19353 |
| `TROVO_KEY` | Trovo stream key | URL built in (`rtmp://livepush.trovo.live/live/`) |
| `TWITCH_URL` + `TWITCH_KEY` | Twitch ingest server + key | **No default URL — `TWITCH_URL` is required whenever `TWITCH_KEY` is set** (find your ingest server in the Twitch dashboard) |
| `RTMP1_URL`/`RTMP1_KEY` … `RTMP3_URL`/`RTMP3_KEY` | Up to three custom RTMP destinations | Both URL and key required per destination |
| `INGEST_KEY` | Your own inbound stream key | When set, your encoder must use exactly this value as its stream key; publishes with any other key are rejected. The key never leaves the container. |
| `INGEST_VALIDATOR_PORT` | Port of the localhost-only ingress-key validator | Default `8082`; internal to the container, never published |
| `RTMP_CHUNK_SIZE` | nginx RTMP chunk size in bytes | Default `4096` |
| `RTMP_STATS_PORT` | Enable a localhost-only RTMP stats endpoint | Unset = disabled; binds `127.0.0.1` inside the container |
| `DEBUG` | Set to any value to print the generated nginx config at startup | Off by default |

Warning: setting a `*_KEY` whose matching `*_URL` is empty (or a URL that is not `rtmp://`/`rtmps://`) makes the container exit immediately with a clear error message. Currently only `TWITCH_URL` has no built-in default.

## Security model

- The application path is random per container start and only appears in your logs — treat it as a secret and never post logs publicly.
- **Ingress key (recommended):** set `INGEST_KEY` and configure your encoder to use it as the stream key. Every publish is verified by a small Go validator that listens on `127.0.0.1` *inside the container only* (never reachable from the network); nginx calls it via the RTMP module's `on_publish` hook and rejects anything that doesn't match. The comparison is constant-time, the key is never written to the nginx config, and a successful match is never logged. If the validator is unreachable, publishes are rejected (fail-closed).
- Outbound platform connections for Facebook, Instagram, Cloudflare and Kick are wrapped in stunnel with full TLS certificate-chain verification.
- Destination environment variables are validated at startup: a key without a valid `rtmp://`/`rtmps://` URL aborts the container with a clear error instead of producing a broken config.

## Management

- Stop / start: `docker stop prism-hardened` / `docker start prism-hardened`
- Change destinations: `docker rm prism-hardened`, then run the `docker run` command again with edited `-e` lines.
- Uninstall: `docker rm prism-hardened` and `docker rmi prism-hardened`.

## Debugging

```bash
docker logs prism-hardened                              # container logs
docker exec prism-hardened cat /etc/nginx/nginx.conf    # generated nginx config
```

## Provenance & license

Derivative work of [Prism](https://github.com/MorrowShore/Prism) by Morrow Shore, licensed under [AGPL-3.0](LICENSE) (see the `LICENSE` file). This project keeps the original license as required and is not affiliated with or endorsed by the original author.
