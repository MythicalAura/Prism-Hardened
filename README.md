# 🔷 prism-hardened

A self-hosted multistreaming relay: stream once from OBS (or any RTMP software) to your own server, and it rebroadcasts to every platform you configure — Twitch, YouTube, Kick, Trovo, Facebook, Instagram, Cloudflare, and up to three custom RTMP destinations.

This repository is a personal, hardened derivative of [Prism](https://github.com/MorrowShore/Prism). It is not affiliated with or endorsed by the original project.

[![CI](https://github.com/MythicalAura/Prism-Hardened/actions/workflows/ci.yml/badge.svg)](https://github.com/MythicalAura/Prism-Hardened/actions/workflows/ci.yml)

## ⚙️ How it works

- A Docker container runs nginx with the RTMP module, listening on port **1935**.
- On startup, a **random application path** is generated; your stream destination is printed in the container logs.
- Every destination you configure via environment variables becomes a `push` target: your single incoming stream is relayed to all of them at the same time.
- Platforms that require TLS on their ingest side (Facebook, Instagram, Cloudflare, Kick) are reached through a built-in **stunnel** wrapper with full certificate verification.
- Optionally, an **ingress key** can be required for incoming streams (see 🔐 below), checked by a tiny Go validator that is unreachable from the network.

## 📺 Destinations

Every platform is enabled by setting its environment variable(s) — see the [⚙️ Environment variables](#️-environment-variables) table below. Omit the lines for platforms you don't use.

### ▶️ YouTube

- **Enable with:** `YOUTUBE_KEY`
- **Ingest URL:** built in (`rtmp://a.rtmp.youtube.com/live2/`)
- **Where to get the key:** YouTube Studio → **Live** in the left menu; your stream key is shown in the stream/encoder setup. You can also set a permanent custom key there.

### 💜 Twitch

- **Enable with:** `TWITCH_URL` + `TWITCH_KEY` — **both are required**; Twitch has no fixed ingest URL, and the container refuses to start if the key is set without a valid URL.
- **Where to get the URL:** your Twitch Creator Dashboard lists the **Primary Ingest Server** nearest to you (e.g. `rtmp://use-edge.contribute.live-video.net/app/`). The URL **must end with a slash** — the stream key is appended directly to it.
- **Where to get the key:** your Twitch stream key (it starts with `live_`).

### 🟢 Kick

- **Enable with:** `KICK_KEY`
- **Ingest:** built in, via stunnel (container port 19353 → Kick's TLS ingest endpoint)
- **Where to get the key:** your Kick Creator Dashboard — the stream key starts with `sk_`.

### 🔵 Facebook

- **Enable with:** `FACEBOOK_KEY`
- **Ingest:** via stunnel (container port 19350 → `live-api-s.facebook.com:443`, i.e. RTMPS)
- **Where to get the key:** when you create a Live video/event in Meta Business Suite (or Facebook), a stream key is provided — put that value here. The relay already knows Facebook's server.

### 📸 Instagram

- **Enable with:** `INSTAGRAM_KEY`
- **Ingest:** via stunnel (container port 19351 → `live-upload.instagram.com:443`)
- **Where to get the key:** Meta Business Suite → Instagram live settings (same flow as Facebook).

### ☁️ Cloudflare

- **Enable with:** `CLOUDFLARE_KEY`
- **Ingest:** via stunnel (container port 19352 → `live.cloudflare.com:443`)
- **Where to get the key:** Cloudflare Dashboard → **Stream** → **Live inputs**: create an input and use its stream key here.

### 🎮 Trovo

- **Enable with:** `TROVO_KEY`
- **Ingest URL:** built in (`rtmp://livepush.trovo.live/live/`)
- **Where to get the key:** your Trovo creator dashboard.

### 🔗 Custom RTMP destinations (up to 3)

- **Enable with:** `RTMP1_URL` + `RTMP1_KEY`, `RTMP2_URL` + `RTMP2_KEY`, `RTMP3_URL` + `RTMP3_KEY` — both values are required per slot.
- **What you can point it at:** any RTMP/RTMPS endpoint — another relay server, Restream, a media server on your LAN, or a second prism-hardened instance for chaining.
- **Rules:** the URL must start with `rtmp://` or `rtmps://` (validated at startup — an invalid value aborts the container with a clear error). Note that containers reach LAN hosts via the Docker bridge gateway (e.g. `rtmp://172.17.0.1:1936/live/`), never via `localhost`.

### 📝 Notes for all destinations

- Outbound keys are per-platform; the random **application path** is only used for the incoming stream.
- All enabled destinations receive the stream simultaneously, and `rtmp_auto_push` keeps retrying if a platform drops the connection.
- If a platform issues you a new key, recreate the container with the new `-e` value.

## 🔐 Security & ingress key

- The application path is random per container start and only appears in your logs — **treat it as a secret** and never post logs publicly.
- **Ingress key (recommended):** set `INGEST_KEY` and configure your encoder to use it as the stream key. Every publish is verified by a small Go validator that listens on `127.0.0.1` *inside the container only* (never reachable from the network); nginx calls it via the RTMP module's `on_publish` hook and rejects anything that doesn't match. The comparison is constant-time, the key is never written to the nginx config, and a successful match is never logged. If the validator is unreachable, publishes are rejected (fail-closed).
- Outbound platform connections for Facebook, Instagram, Cloudflare and Kick are wrapped in stunnel with **full TLS certificate-chain verification**.
- Destination environment variables are validated at startup: a key without a valid `rtmp://`/`rtmps://` URL aborts the container with a clear error instead of producing a broken config.
- The build itself is pinned and slim: nginx 1.26.3 + nginx-rtmp-module 1.2.2 from SHA256-verified tarballs, a digest-pinned Go toolchain for the validator, Debian bookworm-slim runtime, and a TCP healthcheck on 1935.

## ✅ Requirements

- A Linux server (VPS or dedicated) — Ubuntu or Debian recommended. The Quick start below walks through SSH access, Docker installation and firewall setup from scratch.
- Sizing: ~2 vCPU / 2 GB RAM comfortably handles 1080p60 to several destinations.
- Outbound access from the server to your streaming platforms.

## 🚀 Quick start

1. **SSH into your VPS:**

```bash
ssh root@<server-IP>
```

   - On the first connection you'll be asked to confirm the host's fingerprint — type `yes`.
   - The password prompt shows **nothing** while you type (no `*`, no cursor movement) — that's normal, not a freeze. Use the password from your VPS provider's dashboard, or the SSH key you set up.

2. **Install Docker** (Ubuntu/Debian):

```bash
sudo apt update
sudo apt upgrade -y        # optional on a fresh VPS; can take a few minutes
sudo apt install -y docker.io
sudo systemctl enable --now docker
docker --version           # sanity check: should print a version
```

   - This project uses plain `docker build` / `docker run` only — Docker Compose is not needed.
   - If you log in as a non-root user: run `sudo usermod -aG docker $USER`, then log out and back in (or prefix every `docker` command with `sudo`).

3. **Open the ingest port (1935):**

```bash
sudo ufw allow 1935/tcp    # only needed if ufw is active on the server
```

   - Also allow inbound TCP 1935 in your **VPS provider's** firewall panel (Hetzner Cloud Firewall, OVH, DigitalOcean Cloud Firewall, …) — that is separate from the server's own firewall. Without it, OBS can't connect even when everything else is correct.

4. **Get the image and build it:**

   Option A — build straight from GitHub (no clone needed):

```bash
docker build -t prism-hardened https://github.com/MythicalAura/Prism-Hardened.git
```

   (Pin a version by appending `#main` or `#<tag>` to the URL.)

   Option B — clone first, then build from the folder:

```bash
git clone https://github.com/MythicalAura/Prism-Hardened && cd Prism-Hardened
docker build -t prism-hardened .
```

   Either way, verify the result:

```bash
docker images prism-hardened
```

   You should see a `prism-hardened` / `latest` row of roughly 240 MB.

5. **Start the container** with one `-e` line per destination. **Remove the lines for platforms you don't use.**

```bash
docker run -d -p 1935:1935 --name prism-hardened \
  --restart unless-stopped \
  -e INGEST_KEY="pick-a-private-key" \
  -e YOUTUBE_KEY="your-youtube-stream-key" \
  -e TWITCH_URL="rtmp://your-region.contribute.live-video.net/app/" \
  -e TWITCH_KEY="live_your-twitch-stream-key" \
  -e KICK_KEY="sk_your-kick-stream-key" \
  prism-hardened
```

Tip: to keep secrets out of your shell history, put the `-e` lines in an `--env-file` instead.

6. **Read your stream destination from the logs:**

```bash
docker logs prism-hardened
```

```
# ======================================
# ======================================
# Your Stream Destination: rtmp://123.123.123.123/eeKZWH4iDPyo
# ======================================
# Your Stream Key: REQUIRED - it must equal INGEST_KEY
# ======================================
```

(Without `INGEST_KEY` the last line instead reads `Your Stream Key Does Not Matter`.)

7. In OBS → Settings → Stream: Service `Custom...`, Server = the destination from the logs. Stream Key = your `INGEST_KEY` value — or anything at all if you didn't set one.

8. Start streaming. Test with one or two destinations first.

## 🔌 Ports

| Port | Scope | Purpose |
|---|---|---|
| `1935` | **the only port you publish** | RTMP ingest from OBS / any encoder |
| `19350`–`19353` | container-internal | stunnel endpoints: Facebook / Instagram / Cloudflare / Kick |
| `8082` (`INGEST_VALIDATOR_PORT`) | container-internal, `127.0.0.1` only | ingress-key validator |
| `RTMP_STATS_PORT` (optional) | container-internal, `127.0.0.1` only | RTMP stats endpoint |

## ⚙️ Environment variables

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

## 🧪 Testing

A self-contained harness lives in [`tests/e2e.sh`](tests/e2e.sh). It builds the image, starts a container and verifies:

- the container becomes healthy and prints a parseable destination banner,
- the **ingress key** is enforced: a wrong key is rejected, the correct key is accepted (validator decisions are checked in the logs),
- the optional stats endpoint answers on `127.0.0.1` and **refuses** connections from the container's external interface,
- a synthetic RTMP stream (ffmpeg) is accepted end-to-end.

```bash
# loopback mode - no credentials needed (this is what CI runs)
bash tests/e2e.sh

# real sink mode - the relay also pushes to YouTube; confirm the stream in YouTube Studio
YOUTUBE_STREAM_KEY="your-youtube-stream-key" bash tests/e2e.sh
```

Requirements: `docker`, `ffmpeg` and `bash` (Git Bash works on Windows). The GitHub Actions workflow (`.github/workflows/ci.yml`) runs shellcheck, `gofmt`/`go vet`, the image build and the harness in loopback mode on every push to `main`.

## 🛠️ Management

- Stop / start: `docker stop prism-hardened` / `docker start prism-hardened`
- Change destinations: `docker rm prism-hardened`, then run the `docker run` command again with edited `-e` lines.
- ⚠️ The application path is **re-randomized on every container start** (including `docker restart`) — after a restart, copy the new destination from the logs into OBS.
- Uninstall: `docker rm prism-hardened` and `docker rmi prism-hardened`.

## 🐞 Debugging

```bash
docker logs prism-hardened                              # container logs: banner, validator decisions, nginx
docker exec prism-hardened cat /etc/nginx/nginx.conf    # generated nginx config
docker exec prism-hardened cat /etc/nginx/stats.conf    # stats config (a placeholder unless RTMP_STATS_PORT is set)

# live stream stats (only when RTMP_STATS_PORT is set; loopback inside the container):
docker exec prism-hardened curl -s "http://127.0.0.1:<RTMP_STATS_PORT>/stats"
```

## 📜 Provenance & license

Derivative work of [Prism](https://github.com/MorrowShore/Prism) by Morrow Shore, licensed under [AGPL-3.0](LICENSE) (see the `LICENSE` file). This project keeps the original license as required and is not affiliated with or endorsed by the original author.
