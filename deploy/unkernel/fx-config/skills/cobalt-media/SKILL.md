---
name: cobalt-media
description: Download and process video, audio, and animated WebP media inside the on-device Unkernel VM using Cobalt API, yt-dlp (QuickJS), ffmpeg/ffprobe, and img2webp.
---

# Cobalt Media Recipes (Unkernel VM)

Always write outputs and large temporary files under `/mnt/io/` (never `/tmp`, which is RAM-backed).

## 1. Download via Local Cobalt API (`alpine-cobalt` profile)

Start Cobalt if not already running, resolve the URL, and save the stream to `/mnt/io/`:

```sh
cobalt-svc status cobalt >/dev/null 2>&1 || cobalt-svc start cobalt

# Wait briefly for :9000 if just started
for i in 1 2 3 4 5 6 7 8 9 10; do
    curl -fsS http://127.0.0.1:9000/ >/dev/null 2>&1 && break
    sleep 0.5
done

resp=$(curl -fsS -X POST http://127.0.0.1:9000/ \
    -H 'Accept: application/json' \
    -H 'Content-Type: application/json' \
    -d '{"url":"https://x.com/user/status/1234567890"}')

status=$(printf '%s' "$resp" | jq -r '.status')
case "$status" in
    tunnel|redirect)
        dl_url=$(printf '%s' "$resp" | jq -r '.url')
        fname=$(printf '%s' "$resp" | jq -r '.filename // "download.mp4"')
        curl -fsSL "$dl_url" -o "/mnt/io/$fname"
        ;;
    picker)
        printf '%s' "$resp" | jq -r '.picker[] | "\(.type)\t\(.url)"'
        ;;
    *)
        printf 'Cobalt error: %s\n' "$resp" >&2
        exit 1
        ;;
esac
```

## 2. Download via `yt-dlp` (with QuickJS)

`/etc/yt-dlp/config` already sets `--no-js-runtimes --js-runtimes quickjs`, and you can pass `--js-runtimes quickjs` explicitly if needed:

```sh
# Inspect metadata without downloading
yt-dlp --js-runtimes quickjs -J --no-warnings -- "https://www.youtube.com/watch?v=VIDEO_ID" \
    | jq '{title, duration, uploader, formats: (.formats | length)}'

# Download best MP4-compatible video+audio directly to /mnt/io
mkdir -p /mnt/io/.tmp
yt-dlp --js-runtimes quickjs \
    -P /mnt/io --paths temp:/mnt/io/.tmp \
    -f "bv*[ext=mp4]+ba[ext=m4a]/b[ext=mp4]/bv*+ba/b" \
    --merge-output-format mp4 \
    -o "%(title).80s [%(id)s].%(ext)s" \
    -- "https://www.youtube.com/watch?v=VIDEO_ID"
```

## 3. Probe Media Streams (`ffprobe`)

```sh
ffprobe -v error -show_format -show_streams -of json /mnt/io/input.mp4 \
    | jq '{duration: .format.duration, size: .format.size, streams: [.streams[] | {codec_type, codec_name, width, height, r_frame_rate, sample_rate}]}'
```

## 4. Lossless Trim (`ffmpeg -c:v copy`)

Put `-ss` **before** `-i` for fast keyframe-aligned input seeking without re-encoding:

```sh
ffmpeg -y -hide_banner -loglevel error \
    -ss 00:00:05 -to 00:00:18 \
    -i /mnt/io/input.mp4 \
    -c copy \
    -movflags +faststart \
    /mnt/io/trimmed.mp4
```

If audio clicks or drifts at the cut point, copy video (`-c:v copy`) and re-encode only audio:

```sh
ffmpeg -y -hide_banner -loglevel error \
    -ss 00:00:05 -t 13 \
    -i /mnt/io/input.mp4 \
    -c:v copy -c:a aac -b:a 192k \
    -movflags +faststart \
    /mnt/io/trimmed.mp4
```

## 5. EBU R128 `-14 LUFS` Loudness Normalization (`loudnorm`)

Keep `-c:v copy` so video is untouched and only audio is leveled to `-14 LUFS` (`TP=-1.5 dBTP`, `LRA=11 LU`):

```sh
# Single-pass loudnorm (fast, good for short clips)
ffmpeg -y -hide_banner -loglevel error \
    -i /mnt/io/input.mp4 \
    -c:v copy \
    -af "loudnorm=I=-14:TP=-1.5:LRA=11" \
    -c:a aac -b:a 192k -ar 48000 \
    -movflags +faststart \
    /mnt/io/leveled.mp4
```

For accurate two-pass normalization on a clip:

```sh
# Pass 1: measure
stats=$(ffmpeg -hide_banner -i /mnt/io/input.mp4 \
    -af "loudnorm=I=-14:TP=-1.5:LRA=11:print_format=json" \
    -f null - 2>&1 | sed -n '/^{/,/^}/p')

I=$(printf '%s' "$stats" | jq -r '.input_i')
TP=$(printf '%s' "$stats" | jq -r '.input_tp')
LRA=$(printf '%s' "$stats" | jq -r '.input_lra')
TH=$(printf '%s' "$stats" | jq -r '.input_thresh')
OFF=$(printf '%s' "$stats" | jq -r '.target_offset')

# Pass 2: apply linear gain
ffmpeg -y -hide_banner -loglevel error \
    -i /mnt/io/input.mp4 \
    -c:v copy \
    -af "loudnorm=I=-14:TP=-1.5:LRA=11:measured_I=${I}:measured_TP=${TP}:measured_LRA=${LRA}:measured_thresh=${TH}:offset=${OFF}:linear=true" \
    -c:a aac -b:a 192k -ar 48000 \
    -movflags +faststart \
    /mnt/io/leveled.mp4
```

## 6. Animated WebP Creation (`ffmpeg` + `img2webp`)

Extract scaled frames to `/mnt/io/.tmp/` and pack an animated WebP with `img2webp` (e.g. 15 fps -> `-d 67` ms per frame, max 512px wide):

```sh
frames_dir="/mnt/io/.tmp/webp-frames-$$"
mkdir -p "$frames_dir"

ffmpeg -y -hide_banner -loglevel error \
    -ss 0 -t 4 \
    -i /mnt/io/input.mp4 \
    -vf "fps=15,scale='min(512,iw)':-1:flags=lanczos" \
    "$frames_dir/frame_%04d.png"

img2webp -loop 0 -d 67 -lossy -q 75 -m 4 \
    "$frames_dir"/frame_*.png \
    -o /mnt/io/clip.webp

rm -rf "$frames_dir"
```

Keep duration short (2–6 s) and dimensions <= 512 px to stay fast and compact.
