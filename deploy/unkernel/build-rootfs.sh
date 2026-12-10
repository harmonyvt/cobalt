#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)
OUT_DIR="$SCRIPT_DIR/dist"

mkdir -p "$OUT_DIR"

GIT_COMMIT=$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo "0000000000000000000000000000000000000000")
GIT_BRANCH=$(git -C "$REPO_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "main")
GIT_REMOTE=$(git -C "$REPO_ROOT" remote get-url origin 2>/dev/null || true)
[ -n "$GIT_REMOTE" ] || GIT_REMOTE="https://github.com/harmonyvt/cobalt.git"
GIT_TIMESTAMP=$(date +%s)

echo "==> Building ARM64 Alpine EROFS rootfs images..."
echo "    repo:   $REPO_ROOT"
echo "    commit: $GIT_COMMIT ($GIT_BRANCH)"
echo "    output: $OUT_DIR"

DOCKER_BUILDKIT=1 docker build \
    --platform linux/arm64 \
    --target export \
    --build-arg "GIT_COMMIT=$GIT_COMMIT" \
    --build-arg "GIT_BRANCH=$GIT_BRANCH" \
    --build-arg "GIT_REMOTE=$GIT_REMOTE" \
    --build-arg "GIT_TIMESTAMP=$GIT_TIMESTAMP" \
    --output "type=local,dest=$OUT_DIR" \
    -f "$SCRIPT_DIR/Dockerfile.rootfs" \
    "$REPO_ROOT"

BUILT_AT=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
SHORT_COMMIT=$(printf '%s' "$GIT_COMMIT" | cut -c1-7)
ROOTFS_VERSION="${ROOTFS_VERSION:-$(date -u +"%Y.%m.%d")-${SHORT_COMMIT}}"
FX_VERSION="${FX_VERSION:-0.0.20}"

node - "$OUT_DIR" "$GIT_COMMIT" "$GIT_BRANCH" "$BUILT_AT" "$ROOTFS_VERSION" "$FX_VERSION" <<'NODE'
import { createHash } from "node:crypto";
import { createReadStream } from "node:fs";
import { stat, writeFile } from "node:fs/promises";
import path from "node:path";

const [outDir, gitCommit, gitBranch, builtAt, version, fxVersion] = process.argv.slice(2);
const specs = [
    { name: "alpine-cobalt.erofs", profile: "full" },
    { name: "alpine-workbench.erofs", profile: "workbench" },
];

async function hashFile(filePath) {
    const hash = createHash("sha256");
    for await (const chunk of createReadStream(filePath)) {
        hash.update(chunk);
    }
    return hash.digest("hex");
}

const images = [];
for (const spec of specs) {
    const fullPath = path.join(outDir, spec.name);
    const st = await stat(fullPath);
    const sha256 = await hashFile(fullPath);
    images.push({
        name: spec.name,
        profile: spec.profile,
        bytes: st.size,
        sha256,
        url: `/unkernel/assets/${spec.name}`,
        includes_agent: true,
        agent_cli: "fx",
    });
}

const manifest = {
    version,
    updated_at: builtAt,
    schema_version: 2,
    arch: "aarch64",
    alpine: "3.23",
    compression: "lz4hc,9",
    volume_label: "kwroot",
    fx_version: fxVersion,
    git_commit: gitCommit,
    git_branch: gitBranch,
    images,
};

const manifestPath = path.join(outDir, "manifest.json");
await writeFile(manifestPath, JSON.stringify(manifest, null, 2) + "\n", "utf8");

console.log("\n==> Built EROFS images:");
for (const info of images) {
    const mib = (info.bytes / (1024 * 1024)).toFixed(2);
    console.log(`  ${info.name} (${info.profile}): ${info.bytes} bytes (${mib} MiB)  sha256:${info.sha256}`);
}
console.log(`  version:  ${manifest.version}`);
console.log(`  manifest: ${manifestPath}`);
NODE
