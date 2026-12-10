#!/usr/bin/env bash
set -euo pipefail

# Publish Unkernel EROFS rootfs images and manifest.json to Cloudflare R2
# (bucket: cobalt-originals, prefix: unkernel/).
#
# Usage:
#   ./deploy/unkernel/publish-rootfs.sh [--dry-run]
#
# Environment overrides:
#   R2_BUCKET=cobalt-originals
#   R2_PREFIX=unkernel
#   CF_BIN=/path/to/cf

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
DIST_DIR="$SCRIPT_DIR/dist"
MANIFEST_PATH="$DIST_DIR/manifest.json"
R2_BUCKET="${R2_BUCKET:-cobalt-originals}"
R2_PREFIX="${R2_PREFIX:-unkernel}"

DRY_RUN=0
for arg in "$@"; do
    case "$arg" in
        --dry-run|-n)
            DRY_RUN=1
            ;;
        -h|--help)
            cat <<'EOF'
Usage: ./deploy/unkernel/publish-rootfs.sh [--dry-run]

Verifies alpine-cobalt.erofs, alpine-workbench.erofs, and manifest.json in
deploy/unkernel/dist/ (checking exact byte sizes and SHA-256 digests), then
uploads the .erofs assets followed by manifest.json to Cloudflare R2
(cobalt-originals/unkernel/).

Options:
  --dry-run, -n   Verify local files and SHA-256s and print exact upload
                  commands without writing to Cloudflare R2.
EOF
            exit 0
            ;;
        *)
            echo "error: unknown argument: $arg" >&2
            exit 2
            ;;
    esac
done

CF_BIN="${CF_BIN:-}"
if [ -z "$CF_BIN" ]; then
    if [ -x "$REPO_ROOT/deploy/cloudflare/api/node_modules/.bin/cf" ]; then
        CF_BIN="$REPO_ROOT/deploy/cloudflare/api/node_modules/.bin/cf"
    elif command -v cf >/dev/null 2>&1; then
        CF_BIN=$(command -v cf)
    else
        echo "error: Cloudflare CLI 'cf' not found (expected $REPO_ROOT/deploy/cloudflare/api/node_modules/.bin/cf or cf in PATH)" >&2
        exit 1
    fi
fi

if [ ! -f "$MANIFEST_PATH" ]; then
    echo "error: missing $MANIFEST_PATH (run ./deploy/unkernel/build-rootfs.sh first)" >&2
    exit 1
fi

echo "==> Verifying Unkernel rootfs artifacts in $DIST_DIR..."
node - "$DIST_DIR" "$MANIFEST_PATH" <<'NODE'
import { createHash } from "node:crypto";
import { createReadStream } from "node:fs";
import { readFile, stat } from "node:fs/promises";
import path from "node:path";

const [distDir, manifestPath] = process.argv.slice(2);
const raw = await readFile(manifestPath, "utf8");
const manifest = JSON.parse(raw);

if (typeof manifest.version !== "string" || !manifest.version.trim()) {
    throw new Error("manifest.json missing non-empty version");
}
if (typeof manifest.updated_at !== "string" || !manifest.updated_at.trim()) {
    throw new Error("manifest.json missing updated_at");
}
if (!Array.isArray(manifest.images) || manifest.images.length === 0) {
    throw new Error("manifest.json missing non-empty images array");
}

const required = new Set(["alpine-cobalt.erofs", "alpine-workbench.erofs"]);
for (const img of manifest.images) {
    if (!img || typeof img.name !== "string" || !/^[a-z0-9._-]+\.(erofs|wasm)$/.test(img.name)) {
        throw new Error(`invalid image name in manifest: ${JSON.stringify(img?.name)}`);
    }
    const filePath = path.join(distDir, img.name);
    const st = await stat(filePath);
    if (st.size !== img.bytes) {
        throw new Error(`${img.name}: size mismatch (disk=${st.size}, manifest=${img.bytes})`);
    }
    const hash = createHash("sha256");
    for await (const chunk of createReadStream(filePath)) {
        hash.update(chunk);
    }
    const actualSha = hash.digest("hex");
    if (actualSha !== String(img.sha256).toLowerCase()) {
        throw new Error(`${img.name}: sha256 mismatch (disk=${actualSha}, manifest=${img.sha256})`);
    }
    required.delete(img.name);
    const mib = (st.size / (1024 * 1024)).toFixed(2);
    console.log(`  OK  ${img.name}  profile=${img.profile}  ${st.size} bytes (${mib} MiB)  sha256:${actualSha}  agent=${img.agent_cli ?? "none"}`);
}

if (required.size > 0) {
    throw new Error(`manifest.json missing required images: ${[...required].join(", ")}`);
}

const manifestSt = await stat(manifestPath);
const manifestSha = createHash("sha256").update(raw).digest("hex");
console.log(`  OK  manifest.json  version=${manifest.version}  ${manifestSt.size} bytes  sha256:${manifestSha}`);
NODE

upload_one() {
    local name="$1"
    local file="$2"
    local content_type="$3"
    local key="${R2_PREFIX}/${name}"
    local cmd=(
        "$CF_BIN" r2 objects put "$key"
        --bucket-name "$R2_BUCKET"
        --file "$file"
        --content-type "$content_type"
    )

    if [ "$DRY_RUN" -eq 1 ]; then
        printf '[dry-run] '
        printf '%q ' "${cmd[@]}"
        printf '\n'
    else
        echo "==> Uploading ${R2_BUCKET}/${key} (${content_type})..."
        "${cmd[@]}"
    fi
}

echo ""
if [ "$DRY_RUN" -eq 1 ]; then
    echo "==> Dry run (no changes written to R2 bucket ${R2_BUCKET}):"
else
    echo "==> Publishing to R2 bucket ${R2_BUCKET} (prefix ${R2_PREFIX}/):"
fi

# Upload binary rootfs assets BEFORE manifest.json so clients never read a manifest pointing to missing blobs.
upload_one "alpine-workbench.erofs" "$DIST_DIR/alpine-workbench.erofs" "application/octet-stream"
upload_one "alpine-cobalt.erofs" "$DIST_DIR/alpine-cobalt.erofs" "application/octet-stream"
upload_one "manifest.json" "$MANIFEST_PATH" "application/json"

if [ "$DRY_RUN" -eq 1 ]; then
    echo "==> Dry run complete."
else
    echo "==> Publish complete."
fi
