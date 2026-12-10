#!/usr/bin/env bash
set -euo pipefail

# Fetches pinned pithings/unkernel v0.3.0 web SDK, unkernel.wasm, and alpine.erofs
# into Resources/vendor/ with SHA-256 verification.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENDOR_DIR="${SCRIPT_DIR}/Resources/vendor"

UNKERNEL_TAG="${UNKERNEL_TAG:-v0.3.0-261202-b033dc7}"
BASE_URL="https://github.com/pithings/unkernel/releases/download/${UNKERNEL_TAG}"

# Pinned SHA-256 checksums for default tag v0.3.0-261202-b033dc7
DEFAULT_TGZ_SHA256="8d080d9446794c444e5a86704781d23e7ce33638c795d2293338a728977a91c3"
DEFAULT_ALPINE_SHA256="2826402c876e22d1ac0fa07d9324eb66273234aaaf8e81b8b8521db517e3c395"
DEFAULT_WASM_SHA256="afc466ff6a95373c20806ca3f78def37481f80556c396cddfec0cf6cd9e80fae"
DEFAULT_WEB_MJS_SHA256="aa68156463de6b3194b1372832d2265bd064e8767d5bd80c14e2a57e953d47c7"
DEFAULT_CORE_MJS_SHA256="5d9a5b391998d89c77cd65808dc8c90e96b67d45bfd657e7bd1e6bccbc11a8dc"

verify_sha256() {
  local file="$1"
  local expected="$2"
  local actual
  actual="$(shasum -a 256 "$file" | awk '{print $1}')"
  if [[ "$actual" != "$expected" ]]; then
    echo "ERROR: SHA-256 mismatch for $(basename "$file")" >&2
    echo "  expected: $expected" >&2
    echo "  actual:   $actual" >&2
    exit 1
  fi
  echo "  verified SHA-256: $actual ($(basename "$file"))"
}

mkdir -p "${VENDOR_DIR}/_chunks"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Fetching unkernel ${UNKERNEL_TAG} assets into ${VENDOR_DIR}..."

# 1. Fetch unkernel.tgz (web SDK + unkernel.wasm)
TGZ_PATH="${TMP_DIR}/unkernel.tgz"
curl -fSL "${BASE_URL}/unkernel.tgz" -o "${TGZ_PATH}"
if [[ "${UNKERNEL_TAG}" == "v0.3.0-261202-b033dc7" ]]; then
  verify_sha256 "${TGZ_PATH}" "${DEFAULT_TGZ_SHA256}"
fi

tar -xzf "${TGZ_PATH}" -C "${TMP_DIR}" \
  package/dist/web.mjs \
  package/dist/_chunks/core.mjs \
  package/dist/unkernel.wasm \
  package/LICENSE \
  package/LICENSE-MIT

cp "${TMP_DIR}/package/dist/web.mjs" "${VENDOR_DIR}/web.mjs"
cp "${TMP_DIR}/package/dist/_chunks/core.mjs" "${VENDOR_DIR}/_chunks/core.mjs"
cp "${TMP_DIR}/package/dist/unkernel.wasm" "${VENDOR_DIR}/unkernel.wasm"
cp "${TMP_DIR}/package/LICENSE" "${VENDOR_DIR}/LICENSE"
cp "${TMP_DIR}/package/LICENSE-MIT" "${VENDOR_DIR}/LICENSE-MIT"

if [[ "${UNKERNEL_TAG}" == "v0.3.0-261202-b033dc7" ]]; then
  verify_sha256 "${VENDOR_DIR}/web.mjs" "${DEFAULT_WEB_MJS_SHA256}"
  verify_sha256 "${VENDOR_DIR}/_chunks/core.mjs" "${DEFAULT_CORE_MJS_SHA256}"
  verify_sha256 "${VENDOR_DIR}/unkernel.wasm" "${DEFAULT_WASM_SHA256}"
fi

# 2. Fetch alpine.erofs
ALPINE_PATH="${VENDOR_DIR}/alpine.erofs"
if [[ -f "${ALPINE_PATH}" && "${UNKERNEL_TAG}" == "v0.3.0-261202-b033dc7" ]]; then
  EXISTING_SHA="$(shasum -a 256 "${ALPINE_PATH}" | awk '{print $1}')"
  if [[ "${EXISTING_SHA}" == "${DEFAULT_ALPINE_SHA256}" ]]; then
    echo "  cached alpine.erofs already verified (${EXISTING_SHA})"
  else
    curl -fSL "${BASE_URL}/alpine.erofs" -o "${ALPINE_PATH}"
    verify_sha256 "${ALPINE_PATH}" "${DEFAULT_ALPINE_SHA256}"
  fi
else
  curl -fSL "${BASE_URL}/alpine.erofs" -o "${ALPINE_PATH}"
  if [[ "${UNKERNEL_TAG}" == "v0.3.0-261202-b033dc7" ]]; then
    verify_sha256 "${ALPINE_PATH}" "${DEFAULT_ALPINE_SHA256}"
  fi
fi

cat > "${VENDOR_DIR}/manifest.json" <<EOF
{
  "tag": "${UNKERNEL_TAG}",
  "files": {
    "web.mjs": "$(shasum -a 256 "${VENDOR_DIR}/web.mjs" | awk '{print $1}')",
    "_chunks/core.mjs": "$(shasum -a 256 "${VENDOR_DIR}/_chunks/core.mjs" | awk '{print $1}')",
    "unkernel.wasm": "$(shasum -a 256 "${VENDOR_DIR}/unkernel.wasm" | awk '{print $1}')",
    "alpine.erofs": "$(shasum -a 256 "${VENDOR_DIR}/alpine.erofs" | awk '{print $1}')"
  }
}
EOF

echo "Done! Populated ${VENDOR_DIR}:"
ls -lh "${VENDOR_DIR}" "${VENDOR_DIR}/_chunks"
