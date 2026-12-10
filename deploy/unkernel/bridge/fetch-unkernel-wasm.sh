#!/usr/bin/env bash
set -euo pipefail

# Reproducibly fetches or copies pinned unkernel@0.3.0-261208-e33fa0c web assets
# (web.mjs, _chunks/core.mjs, unkernel.wasm, LICENSE*) into
# apple/Cobalt/Resources/Unkernel/vendor/ with strict SHA-256 verification.
#
# Preference order:
#   1. Already-present files in apple/Cobalt/Resources/Unkernel/vendor/ matching SHA-256
#   2. Local deploy/unkernel/node_modules/unkernel/dist/ matching SHA-256 (zero network)
#   3. Download pinned npm/GitHub release tarball for v0.3.0-261208-e33fa0c

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
LOCAL_PKG_DIR="${REPO_ROOT}/deploy/unkernel/node_modules/unkernel"
OUT_VENDOR_DIR="${REPO_ROOT}/apple/Cobalt/Resources/Unkernel/vendor"

UNKERNEL_VERSION="${UNKERNEL_VERSION:-0.3.0-261208-e33fa0c}"
UNKERNEL_TAG="v${UNKERNEL_VERSION}"

# Pinned SHA-256 checksums for unkernel@0.3.0-261208-e33fa0c
PINNED_WASM_SHA256="d22b3b9da315ac1ac3f4553eb3df3b9f3387d5ca4d62182189722f44e3f1085e"
PINNED_WEB_MJS_SHA256="6444d3a40ed733c51743ba54b4561840845aad6574b2abadb7e1864cfca196d7"
PINNED_CORE_MJS_SHA256="0bc429d2c4170ed77f3eacac3e0dd378ad47b23b6ab28973e69426e4a079ef75"

sha256_of() {
  shasum -a 256 "$1" | awk '{print $1}'
}

verify_sha256() {
  local file="$1"
  local expected="$2"
  local actual
  actual="$(sha256_of "$file")"
  if [[ "$actual" != "$expected" ]]; then
    echo "ERROR: SHA-256 mismatch for $file" >&2
    echo "  expected: $expected" >&2
    echo "  actual:   $actual" >&2
    exit 1
  fi
  echo "  verified SHA-256: ${actual} ($(basename "$file"))"
}

is_verified_file() {
  local file="$1"
  local expected="$2"
  [[ -f "$file" ]] && [[ "$(sha256_of "$file")" == "$expected" ]]
}

mkdir -p "${OUT_VENDOR_DIR}/_chunks"

echo "Ensuring unkernel@${UNKERNEL_VERSION} web SDK & unkernel.wasm in ${OUT_VENDOR_DIR}..."

# Fast path: already populated and verified in destination
if [[ "${UNKERNEL_VERSION}" == "0.3.0-261208-e33fa0c" ]] \
  && is_verified_file "${OUT_VENDOR_DIR}/unkernel.wasm" "${PINNED_WASM_SHA256}" \
  && is_verified_file "${OUT_VENDOR_DIR}/web.mjs" "${PINNED_WEB_MJS_SHA256}" \
  && is_verified_file "${OUT_VENDOR_DIR}/_chunks/core.mjs" "${PINNED_CORE_MJS_SHA256}"; then
  echo "  cached unkernel@${UNKERNEL_VERSION} assets already verified."
  exit 0
fi

# Local offline path: copy from deploy/unkernel/node_modules/unkernel
if [[ -f "${LOCAL_PKG_DIR}/dist/unkernel.wasm" ]] \
  && [[ -f "${LOCAL_PKG_DIR}/dist/web.mjs" ]] \
  && [[ -f "${LOCAL_PKG_DIR}/dist/_chunks/core.mjs" ]]; then
  echo "  copying from local ${LOCAL_PKG_DIR}/dist ..."
  cp "${LOCAL_PKG_DIR}/dist/web.mjs" "${OUT_VENDOR_DIR}/web.mjs"
  cp "${LOCAL_PKG_DIR}/dist/_chunks/core.mjs" "${OUT_VENDOR_DIR}/_chunks/core.mjs"
  cp "${LOCAL_PKG_DIR}/dist/unkernel.wasm" "${OUT_VENDOR_DIR}/unkernel.wasm"
  [[ -f "${LOCAL_PKG_DIR}/LICENSE" ]] && cp "${LOCAL_PKG_DIR}/LICENSE" "${OUT_VENDOR_DIR}/LICENSE-unkernel"
  [[ -f "${LOCAL_PKG_DIR}/LICENSE-MIT" ]] && cp "${LOCAL_PKG_DIR}/LICENSE-MIT" "${OUT_VENDOR_DIR}/LICENSE-unkernel-MIT"
else
  # Remote reproducible fetch from pithings/unkernel release tarball
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  TGZ_PATH="${TMP_DIR}/unkernel.tgz"
  RELEASE_URL="https://github.com/pithings/unkernel/releases/download/${UNKERNEL_TAG}/unkernel.tgz"
  NPM_URL="https://registry.npmjs.org/unkernel/-/unkernel-${UNKERNEL_VERSION}.tgz"

  echo "  downloading unkernel@${UNKERNEL_VERSION}..."
  if ! curl -fSL "${RELEASE_URL}" -o "${TGZ_PATH}" 2>/dev/null; then
    curl -fSL "${NPM_URL}" -o "${TGZ_PATH}"
  fi

  tar -xzf "${TGZ_PATH}" -C "${TMP_DIR}" \
    package/dist/web.mjs \
    package/dist/_chunks/core.mjs \
    package/dist/unkernel.wasm \
    package/LICENSE \
    package/LICENSE-MIT

  cp "${TMP_DIR}/package/dist/web.mjs" "${OUT_VENDOR_DIR}/web.mjs"
  cp "${TMP_DIR}/package/dist/_chunks/core.mjs" "${OUT_VENDOR_DIR}/_chunks/core.mjs"
  cp "${TMP_DIR}/package/dist/unkernel.wasm" "${OUT_VENDOR_DIR}/unkernel.wasm"
  cp "${TMP_DIR}/package/LICENSE" "${OUT_VENDOR_DIR}/LICENSE-unkernel"
  cp "${TMP_DIR}/package/LICENSE-MIT" "${OUT_VENDOR_DIR}/LICENSE-unkernel-MIT"
fi

if [[ "${UNKERNEL_VERSION}" == "0.3.0-261208-e33fa0c" ]]; then
  verify_sha256 "${OUT_VENDOR_DIR}/web.mjs" "${PINNED_WEB_MJS_SHA256}"
  verify_sha256 "${OUT_VENDOR_DIR}/_chunks/core.mjs" "${PINNED_CORE_MJS_SHA256}"
  verify_sha256 "${OUT_VENDOR_DIR}/unkernel.wasm" "${PINNED_WASM_SHA256}"
fi

echo "Done fetching unkernel@${UNKERNEL_VERSION}."
