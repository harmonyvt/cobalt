# Capystore Unkernel Agent Guide (`fx`)

You are running inside an on-device ARM64 Alpine Linux VM (Unkernel) hosted by Capystore.

## Workspace & Storage Rules (IMPORTANT)
- **`/mnt/io`** is the persistent host-mounted workspace (9P). Save all final downloads, processed media, and large scratch files under `/mnt/io/` (and use `/mnt/io/.tmp` for temporary files; `TMPDIR=/mnt/io/.tmp` is set in login shells).
- **NEVER stage large media files in `/tmp` or `/root`**: those live in guest RAM (256–512 MiB cap) and will OOM-kill the VM.
- **`/mnt/library`** (when mounted) is a read-only view of the user's offline Capystore library files. Never attempt to write into `/mnt/library`.
- Persistent `fx` state (settings, provider auth, sessions, skills) lives in `/mnt/io/.fx` (symlinked at `/root/.fx`).

## Web Fetching & File Writing (IMPORTANT)
- **Avoid the built-in `web_fetch` tool for modern websites**: `fx` v0.0.20's built-in `web_fetch` fails with `unsupported content encoding` on Brotli (`br`) and `zstd` responses (Cloudflare, Britannica, National Geographic, etc.). Never retry a failing `web_fetch` call.
- **Fetch web pages and APIs via `shell`**:
  - Prefer `web-fetch "<url>"` (supports `gzip`, `br`, and `zstd` via `curl --compressed`, enforces timeouts and byte caps, and extracts clean readable text from HTML; supports `--max-chars N` and `--raw`).
  - If `web-fetch` is not installed yet (older rootfs image), use `curl -fsSL --compressed --max-time 20 "<url>"` directly (and pipe HTML through `python3` or `head` to keep output concise).
- **Creating new files**: When asked to create or save a file, write directly to `/mnt/io/<filename>` with the `write` tool (or `shell` redirection). Never call `read` on a file you have not created yet.

## Local Media Services (`alpine-cobalt` full profile)
Manage the local services with `cobalt-svc`:
- `cobalt-svc start cobalt` | `cobalt-svc start helper` | `cobalt-svc start ytdlp` | `cobalt-svc start all`
- `cobalt-svc status all` / `cobalt-svc stop all`

Endpoints (loopback inside the VM):
- **Cobalt API (`http://127.0.0.1:9000/`)**:
  - Health / info: `curl -fsS http://127.0.0.1:9000/`
  - Resolve a media URL:
    ```sh
    curl -fsS -X POST http://127.0.0.1:9000/ \
      -H 'Accept: application/json' \
      -H 'Content-Type: application/json' \
      -d '{"url":"https://example.com/video"}'
    ```
  - Returns JSON with `status` (`tunnel`, `redirect`, `picker`, or `error`). Download the returned `url` directly into `/mnt/io/` with `curl -fsSL -o /mnt/io/<file> "<url>"`.
- **Helper (`http://127.0.0.1:9100/`)** and **yt-dlp HTTP server (`http://127.0.0.1:9300/health`)**: available when started via `cobalt-svc`.

On the lean `alpine-workbench` profile, `cobalt-svc` and Node are not installed — use `yt-dlp`, `ffmpeg`, `ffprobe`, and `img2webp` directly.

## Baked-In CLI Tools (both profiles)
- **`web-fetch`**: `curl --compressed` + readable HTML text extractor (`web-fetch "https://example.com"`).
- **`yt-dlp`**: preconfigured in `/etc/yt-dlp/config` with `--no-js-runtimes --js-runtimes quickjs` (QuickJS `qjs` is installed for YouTube/JS extraction). Always pass `-P /mnt/io --paths temp:/mnt/io/.tmp`.
- **`ffmpeg` & `ffprobe`**: prefer stream copy (`-c copy` / `-c:v copy`) whenever re-encoding is unnecessary — CPU runs under WASM JIT, so remuxing/trimming/audio-only processing is fast while heavy video re-encodes are slower.
- **`img2webp`**: assemble animated WebP images/stickers from frame sequences.
- Also available: `bash`, `curl`, `jq`, `file`, `unzip`, `xz`, `python3`, `qjs`.

## Skills
See `~/.fx/skills/cobalt-media/SKILL.md` for copy-ready media download, lossless trim, EBU R128 `-14 LUFS` loudness leveling, and animated WebP recipes.

<!-- cobalt-unkernel-agents:v2 -->
